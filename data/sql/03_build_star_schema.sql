/* ============================================================================
   SCRIPT 03 - build the star schema (schema dw) from the staging tables
   Applies the treatment decisions documented at the bottom of script 02.
   Re-runnable: drops and rebuilds every dw table.

   ASSUMES the database uses a case-insensitive collation (the SQL Server
   default, SQL_Latin1_General_CP1_CI_AS). City names are matched case-insensitively.

   STAR SCHEMA
                         dim_date        dim_city       dim_payment_method
                              \            |             /
     dim_seller --+      +--------------------------------+
                  |      |          fact_orders           |-- dim_customer (one row per PERSON)
                  +--- fact_order_items (grain: order line) -- dim_product
                         (fact_order_items joins to fact_orders on order_id)
                   fx_rate_monthly: currency conversion, joined by month + currency
   ========================================================================== */
USE DukaOnline;
GO

-- ---------------------------------------------------------------------------
-- 0. Drop (facts first because of foreign keys)
-- ---------------------------------------------------------------------------
DROP TABLE IF EXISTS dw.fact_order_items;
DROP TABLE IF EXISTS dw.fact_orders;
DROP TABLE IF EXISTS dw.map_customer_account;
DROP TABLE IF EXISTS dw.dim_customer;
DROP TABLE IF EXISTS dw.dim_seller;
DROP TABLE IF EXISTS dw.dim_product;
DROP TABLE IF EXISTS dw.dim_payment_method;
DROP TABLE IF EXISTS dw.dim_city;
DROP TABLE IF EXISTS dw.dim_date;
DROP TABLE IF EXISTS dw.fx_rate_monthly;
DROP TABLE IF EXISTS dw.dim_currency;
GO

-- ---------------------------------------------------------------------------
-- 1. dim_date  (2024-01-01 .. 2026-01-31: estimated delivery dates run past the data window)
-- ---------------------------------------------------------------------------
CREATE TABLE dw.dim_date (
    date_key              INT          NOT NULL PRIMARY KEY,   -- yyyymmdd
    full_date             DATE         NOT NULL,
    [year]                SMALLINT     NOT NULL,
    [quarter]             TINYINT      NOT NULL,
    month_num             TINYINT      NOT NULL,
    month_name            VARCHAR(12)  NOT NULL,
    year_month            CHAR(7)      NOT NULL,               -- 2025-03
    month_start           DATE         NOT NULL,
    iso_week              TINYINT      NOT NULL,
    day_of_week_num       TINYINT      NOT NULL,               -- Monday = 1
    day_name              VARCHAR(12)  NOT NULL,
    is_weekend            BIT          NOT NULL,
    is_salary_window      BIT          NOT NULL,               -- 25th .. 2nd of the month
    is_black_friday_window BIT         NOT NULL,               -- Fri -2 .. +3 days
    is_ramadan            BIT          NOT NULL,
    is_eid_run_up         BIT          NOT NULL,               -- 10 days before Eid al-Fitr, incl. Eid
    is_december_peak      BIT          NOT NULL                -- 10 .. 24 December
);

WITH d AS (
    SELECT CAST('2024-01-01' AS DATE) AS dt
    UNION ALL
    SELECT DATEADD(DAY, 1, dt) FROM d WHERE dt < CAST('2026-01-31' AS DATE)
)
INSERT dw.dim_date
SELECT CONVERT(INT, CONVERT(CHAR(8), dt, 112)),
       dt,
       YEAR(dt), DATEPART(QUARTER, dt), MONTH(dt), DATENAME(MONTH, dt),
       CONVERT(CHAR(7), dt, 120),
       DATEFROMPARTS(YEAR(dt), MONTH(dt), 1),
       DATEPART(ISO_WEEK, dt),
       (DATEDIFF(DAY, '19000101', dt) % 7) + 1,                -- 1900-01-01 was a Monday
       DATENAME(WEEKDAY, dt),
       CASE WHEN (DATEDIFF(DAY, '19000101', dt) % 7) + 1 IN (6, 7) THEN 1 ELSE 0 END,
       CASE WHEN DAY(dt) >= 25 OR DAY(dt) <= 2 THEN 1 ELSE 0 END,
       CASE WHEN dt BETWEEN '2024-11-27' AND '2024-12-02' OR dt BETWEEN '2025-11-26' AND '2025-12-01' THEN 1 ELSE 0 END,
       CASE WHEN dt BETWEEN '2024-03-11' AND '2024-04-09' OR dt BETWEEN '2025-03-01' AND '2025-03-29' THEN 1 ELSE 0 END,
       CASE WHEN dt BETWEEN '2024-03-31' AND '2024-04-10' OR dt BETWEEN '2025-03-20' AND '2025-03-30' THEN 1 ELSE 0 END,
       CASE WHEN MONTH(dt) = 12 AND DAY(dt) BETWEEN 10 AND 24 THEN 1 ELSE 0 END
FROM d
OPTION (MAXRECURSION 1000);
GO

-- ---------------------------------------------------------------------------
-- 2. dim_city, dim_currency, fx_rate_monthly, dim_payment_method
-- ---------------------------------------------------------------------------
CREATE TABLE dw.dim_city (
    city_key      INT IDENTITY(1,1) PRIMARY KEY,
    city          VARCHAR(60)  NOT NULL,
    country_code  CHAR(2)      NOT NULL,
    country       VARCHAR(40)  NOT NULL,
    currency_code CHAR(3)      NOT NULL,
    city_tier     VARCHAR(20)  NOT NULL,       -- Primary = capital / commercial hub, Secondary = everywhere else
    latitude      DECIMAL(9,6) NULL,
    longitude     DECIMAL(9,6) NULL
);
INSERT dw.dim_city (city, country_code, country, currency_code, city_tier, latitude, longitude)
SELECT city, country_code, country, currency_code, city_tier,
       TRY_CAST(latitude AS DECIMAL(9,6)), TRY_CAST(longitude AS DECIMAL(9,6))
FROM stg.cities;

CREATE TABLE dw.dim_currency (
    currency_code CHAR(3) NOT NULL PRIMARY KEY,
    currency_name VARCHAR(40) NOT NULL,
    country       VARCHAR(40) NOT NULL
);
INSERT dw.dim_currency VALUES ('KES', 'Kenyan Shilling', 'Kenya'), ('UGX', 'Ugandan Shilling', 'Uganda'),
                              ('TZS', 'Tanzanian Shilling', 'Tanzania'), ('RWF', 'Rwandan Franc', 'Rwanda'),
                              ('USD', 'US Dollar', 'Reporting currency');

CREATE TABLE dw.fx_rate_monthly (
    month_start   DATE          NOT NULL,
    currency_code CHAR(3)       NOT NULL REFERENCES dw.dim_currency (currency_code),
    units_per_usd DECIMAL(12,4) NOT NULL,      -- local units for 1 USD; USD row = 1
    PRIMARY KEY (month_start, currency_code)
);
INSERT dw.fx_rate_monthly (month_start, currency_code, units_per_usd)
SELECT TRY_CAST(month_start AS DATE), currency_code, TRY_CAST(units_per_usd AS DECIMAL(12,4)) FROM stg.fx_rates
UNION ALL
SELECT DISTINCT TRY_CAST(month_start AS DATE), 'USD', 1 FROM stg.fx_rates;

CREATE TABLE dw.dim_payment_method (
    payment_method_key INT IDENTITY(1,1) PRIMARY KEY,
    payment_method     VARCHAR(40) NOT NULL UNIQUE,
    method_type        VARCHAR(30) NOT NULL,     -- Mobile Money / Card / Cash on Delivery
    is_prepaid         BIT         NOT NULL
);
INSERT dw.dim_payment_method (payment_method, method_type, is_prepaid) VALUES
    ('M-Pesa', 'Mobile Money', 1), ('Airtel Money', 'Mobile Money', 1), ('MTN MoMo', 'Mobile Money', 1),
    ('Tigo Pesa/Mixx', 'Mobile Money', 1), ('Card', 'Card', 1), ('Cash on Delivery', 'Cash on Delivery', 0);
GO

-- ---------------------------------------------------------------------------
-- 3. dim_customer: ONE ROW PER PERSON (phone_hash). Fixes duplicate accounts.
--    Attributes come from the person's earliest account.
-- ---------------------------------------------------------------------------
CREATE TABLE dw.dim_customer (
    customer_key         INT IDENTITY(1,1) PRIMARY KEY,
    person_id            VARCHAR(40) NOT NULL UNIQUE,      -- phone_hash
    primary_customer_id  VARCHAR(20) NOT NULL,             -- earliest source account
    city_key             INT NULL REFERENCES dw.dim_city (city_key),
    signup_date          DATE NULL,
    signup_date_key      INT NULL,
    acquisition_channel  VARCHAR(40) NULL,
    device_type          VARCHAR(40) NULL,
    source_account_count TINYINT NOT NULL                  -- >1 means the person had duplicate accounts
);

WITH base AS (
    SELECT c.*,
           ROW_NUMBER() OVER (PARTITION BY c.phone_hash ORDER BY TRY_CAST(c.signup_date AS DATE), c.customer_id) AS rn,
           COUNT(*)     OVER (PARTITION BY c.phone_hash) AS account_count
    FROM stg.customers c
)
INSERT dw.dim_customer (person_id, primary_customer_id, city_key, signup_date, signup_date_key,
                        acquisition_channel, device_type, source_account_count)
SELECT b.phone_hash, b.customer_id, ci.city_key,
       TRY_CAST(b.signup_date AS DATE),
       CONVERT(INT, CONVERT(CHAR(8), TRY_CAST(b.signup_date AS DATE), 112)),
       b.acquisition_channel, b.device_type, b.account_count
FROM base b
LEFT JOIN dw.dim_city ci
       ON ci.country_code = b.country_code
      AND ci.city = REPLACE(LTRIM(RTRIM(b.city)), '-', ' ')   -- fixes case, spaces, hyphens
WHERE b.rn = 1;

CREATE TABLE dw.map_customer_account (       -- every source customer_id -> person
    customer_id  VARCHAR(20) NOT NULL PRIMARY KEY,
    customer_key INT NOT NULL REFERENCES dw.dim_customer (customer_key)
);
INSERT dw.map_customer_account (customer_id, customer_key)
SELECT s.customer_id, d.customer_key
FROM stg.customers s JOIN dw.dim_customer d ON d.person_id = s.phone_hash;
GO

-- ---------------------------------------------------------------------------
-- 4. dim_seller, dim_product
-- ---------------------------------------------------------------------------
CREATE TABLE dw.dim_seller (
    seller_key   INT IDENTITY(1,1) PRIMARY KEY,
    seller_id    VARCHAR(20)  NOT NULL UNIQUE,
    seller_name  VARCHAR(120) NOT NULL,
    city_key     INT NULL REFERENCES dw.dim_city (city_key),
    country_code CHAR(2)      NOT NULL,
    seller_tier  VARCHAR(20)  NOT NULL,        -- Gold / Standard / New
    joined_date  DATE NULL
);
INSERT dw.dim_seller (seller_id, seller_name, city_key, country_code, seller_tier, joined_date)
SELECT s.seller_id, s.seller_name, ci.city_key, s.country_code, s.seller_tier, TRY_CAST(s.joined_date AS DATE)
FROM stg.sellers s LEFT JOIN dw.dim_city ci ON ci.city = s.city;

CREATE TABLE dw.dim_product (
    product_key    INT IDENTITY(1,1) PRIMARY KEY,
    product_id     VARCHAR(20)  NOT NULL UNIQUE,
    product_name   VARCHAR(120) NOT NULL,
    category       VARCHAR(60)  NOT NULL,
    base_price_kes INT NULL,
    price_band     VARCHAR(20)  NULL,
    weight_kg      DECIMAL(8,2) NULL
);
INSERT dw.dim_product (product_id, product_name, category, base_price_kes, price_band, weight_kg)
SELECT p.product_id, p.product_name, p.category, x.price,
       CASE WHEN x.price IS NULL THEN NULL
            WHEN x.price <  1000 THEN '1. Under 1k KES'
            WHEN x.price <  5000 THEN '2. 1k-5k KES'
            WHEN x.price < 20000 THEN '3. 5k-20k KES'
            ELSE '4. 20k+ KES' END,
       TRY_CAST(p.weight_kg AS DECIMAL(8,2))
FROM stg.products p
CROSS APPLY (SELECT TRY_CAST(p.base_price_kes AS INT) AS price) x;
GO

-- ---------------------------------------------------------------------------
-- 5. fact_orders  (grain: one row per order)
-- ---------------------------------------------------------------------------
CREATE TABLE dw.fact_orders (
    order_id                 VARCHAR(20)   NOT NULL PRIMARY KEY,
    customer_key             INT           NOT NULL REFERENCES dw.dim_customer (customer_key),
    city_key                 INT           NULL     REFERENCES dw.dim_city (city_key),       -- delivery city
    payment_method_key       INT           NOT NULL REFERENCES dw.dim_payment_method (payment_method_key),
    order_date_key           INT           NOT NULL REFERENCES dw.dim_date (date_key),
    shipped_date_key         INT           NULL,
    estimated_delivery_date_key INT        NULL,
    delivered_date_key       INT           NULL,
    order_date               DATE          NOT NULL,
    order_status             VARCHAR(30)   NOT NULL,
    currency_code            CHAR(3)       NOT NULL REFERENCES dw.dim_currency (currency_code),
    -- money (local currency; use fx_rate_monthly for conversion)
    items_total_local        DECIMAL(18,2) NOT NULL,   -- valid lines only
    shipping_fee_local       DECIMAL(18,2) NOT NULL,
    order_total_local        DECIMAL(18,2) NOT NULL,
    order_total_usd          DECIMAL(18,2) NULL,
    -- basket
    item_lines               INT           NOT NULL,
    units                    INT           NOT NULL,
    seller_count             INT           NOT NULL,
    is_cross_border          BIT           NOT NULL,   -- any seller in a different country than the customer
    has_new_seller           BIT           NOT NULL,
    -- delivery performance (NULL when not measurable)
    days_to_ship             INT           NULL,
    days_to_deliver          INT           NULL,
    days_late                INT           NULL,       -- delivered - estimated; negative = early
    is_late                  BIT           NULL,
    is_failed_delivery       BIT           NOT NULL,
    -- payment
    payment_status_final     VARCHAR(30)   NOT NULL,
    had_failed_payment_attempt BIT         NOT NULL,
    -- review
    review_score             TINYINT       NULL,
    review_date_key          INT           NULL,
    -- customer journey
    order_seq                INT           NOT NULL,   -- nth order of this PERSON
    is_first_order           BIT           NOT NULL,
    days_since_prev_order    INT           NULL,
    has_next_order           BIT           NOT NULL,   -- person ordered again later (any status)
    days_to_next_order       INT           NULL,
    -- data-quality flags
    has_date_anomaly         BIT           NOT NULL,
    has_price_issue          BIT           NOT NULL
);

WITH o AS (        -- de-duplicate exact duplicate rows
    SELECT *, ROW_NUMBER() OVER (PARTITION BY order_id ORDER BY (SELECT NULL)) AS rn
    FROM stg.orders
), o1 AS (         -- typed, one row per order
    SELECT order_id, customer_id, order_status, payment_method, currency_code,
           TRY_CAST(order_date AS DATE)                          AS order_date,
           TRY_CAST(shipping_fee_local AS DECIMAL(18,2))         AS shipping_fee_local,
           TRY_CAST(NULLIF(shipped_date, '') AS DATE)            AS shipped_date,
           TRY_CAST(NULLIF(estimated_delivery_date, '') AS DATE) AS est_date,
           TRY_CAST(NULLIF(delivered_date, '') AS DATE)          AS delivered_date
    FROM o WHERE rn = 1
), il AS (         -- typed order lines
    SELECT order_id, seller_id,
           TRY_CAST(quantity AS INT)                AS qty,
           TRY_CAST(unit_price_local AS DECIMAL(18,2)) AS price,
           TRY_CAST(discount_pct AS DECIMAL(5,2))   AS disc
    FROM stg.order_items
), li AS (         -- line rollup per order
    SELECT il.order_id,
           COUNT(*)                                  AS item_lines,
           SUM(il.qty)                               AS units,
           COUNT(DISTINCT il.seller_id)              AS seller_count,
           SUM(CASE WHEN il.price > 0 THEN ROUND(il.price * il.qty * (1 - il.disc / 100.0), 0) ELSE 0 END) AS items_total_local,
           MAX(CASE WHEN il.price IS NULL OR il.price <= 0 THEN 1 ELSE 0 END) AS has_price_issue,
           MAX(CASE WHEN sl.country_code <> cu.country_code THEN 1 ELSE 0 END) AS is_cross_border,
           MAX(CASE WHEN sl.seller_tier = 'New' THEN 1 ELSE 0 END)             AS has_new_seller
    FROM il
    JOIN o1 ON o1.order_id = il.order_id
    JOIN stg.customers cu ON cu.customer_id = o1.customer_id
    JOIN dw.dim_seller sl ON sl.seller_id = il.seller_id
    GROUP BY il.order_id
), pay AS (        -- one final payment status per order (non-failed row wins)
    SELECT order_id, payment_status,
           ROW_NUMBER() OVER (PARTITION BY order_id
                              ORDER BY CASE WHEN payment_status = 'failed' THEN 1 ELSE 0 END, payment_id DESC) AS rn,
           MAX(CASE WHEN payment_status = 'failed' THEN 1 ELSE 0 END) OVER (PARTITION BY order_id) AS had_failed
    FROM stg.payments
), rv AS (         -- one review per order
    SELECT order_id,
           TRY_CAST(review_score AS INT)          AS score,
           TRY_CAST(review_creation_date AS DATE) AS review_date,
           ROW_NUMBER() OVER (PARTITION BY order_id ORDER BY review_id) AS rn
    FROM stg.reviews
), calc AS (       -- join everything, derive measures
    SELECT o1.order_id, m.customer_key, dc.city_key, pm.payment_method_key,
           o1.order_date, o1.order_status, o1.currency_code,
           o1.shipped_date, o1.est_date, o1.delivered_date,
           COALESCE(li.items_total_local, 0)                       AS items_total_local,
           o1.shipping_fee_local,
           COALESCE(li.items_total_local, 0) + o1.shipping_fee_local AS order_total_local,
           ROUND((COALESCE(li.items_total_local, 0) + o1.shipping_fee_local) / fx.units_per_usd, 2) AS order_total_usd,
           COALESCE(li.item_lines, 0)   AS item_lines,
           COALESCE(li.units, 0)        AS units,
           COALESCE(li.seller_count, 0) AS seller_count,
           COALESCE(li.is_cross_border, 0) AS is_cross_border,
           COALESCE(li.has_new_seller, 0)  AS has_new_seller,
           COALESCE(li.has_price_issue, 0) AS has_price_issue,
           CASE WHEN o1.delivered_date < o1.shipped_date THEN 1 ELSE 0 END AS has_date_anomaly,
           COALESCE(pay.payment_status, 'unknown') AS payment_status_final,
           COALESCE(pay.had_failed, 0)             AS had_failed_payment_attempt,
           CASE WHEN rv.score BETWEEN 1 AND 5 AND o1.order_status <> 'canceled' THEN rv.score END AS review_score,
           CASE WHEN rv.score BETWEEN 1 AND 5 AND o1.order_status <> 'canceled' THEN rv.review_date END AS review_date
    FROM o1
    JOIN dw.map_customer_account m ON m.customer_id = o1.customer_id
    JOIN dw.dim_customer dc        ON dc.customer_key = m.customer_key
    JOIN dw.dim_payment_method pm  ON pm.payment_method = o1.payment_method
    LEFT JOIN li  ON li.order_id  = o1.order_id
    LEFT JOIN pay ON pay.order_id = o1.order_id AND pay.rn = 1
    LEFT JOIN rv  ON rv.order_id  = o1.order_id AND rv.rn = 1
    LEFT JOIN dw.fx_rate_monthly fx
           ON fx.currency_code = o1.currency_code
          AND fx.month_start = DATEFROMPARTS(YEAR(o1.order_date), MONTH(o1.order_date), 1)
), seq AS (        -- customer journey via window functions
    SELECT c.*,
           ROW_NUMBER() OVER (PARTITION BY c.customer_key ORDER BY c.order_date, c.order_id) AS order_seq,
           LAG(c.order_date)  OVER (PARTITION BY c.customer_key ORDER BY c.order_date, c.order_id) AS prev_order_date,
           LEAD(c.order_date) OVER (PARTITION BY c.customer_key ORDER BY c.order_date, c.order_id) AS next_order_date
    FROM calc c
)
INSERT dw.fact_orders
      (order_id, customer_key, city_key, payment_method_key, order_date_key, shipped_date_key,
       estimated_delivery_date_key, delivered_date_key, order_date, order_status, currency_code,
       items_total_local, shipping_fee_local, order_total_local, order_total_usd,
       item_lines, units, seller_count, is_cross_border, has_new_seller,
       days_to_ship, days_to_deliver, days_late, is_late, is_failed_delivery,
       payment_status_final, had_failed_payment_attempt, review_score, review_date_key,
       order_seq, is_first_order, days_since_prev_order, has_next_order, days_to_next_order,
       has_date_anomaly, has_price_issue)
SELECT s.order_id, s.customer_key, s.city_key, s.payment_method_key,
       CONVERT(INT, CONVERT(CHAR(8), s.order_date, 112)),
       CONVERT(INT, CONVERT(CHAR(8), s.shipped_date, 112)),
       CONVERT(INT, CONVERT(CHAR(8), s.est_date, 112)),
       CONVERT(INT, CONVERT(CHAR(8), s.delivered_date, 112)),
       s.order_date, s.order_status, s.currency_code,
       s.items_total_local, s.shipping_fee_local, s.order_total_local, s.order_total_usd,
       s.item_lines, s.units, s.seller_count, s.is_cross_border, s.has_new_seller,
       DATEDIFF(DAY, s.order_date, s.shipped_date),
       CASE WHEN s.has_date_anomaly = 0 AND s.delivered_date IS NOT NULL
            THEN DATEDIFF(DAY, s.order_date, s.delivered_date) END,
       CASE WHEN s.has_date_anomaly = 0 AND s.delivered_date IS NOT NULL AND s.est_date IS NOT NULL
            THEN DATEDIFF(DAY, s.est_date, s.delivered_date) END,
       CASE WHEN s.has_date_anomaly = 0 AND s.delivered_date IS NOT NULL AND s.est_date IS NOT NULL
            THEN CASE WHEN s.delivered_date > s.est_date THEN 1 ELSE 0 END END,
       CASE WHEN s.order_status = 'failed_delivery' THEN 1 ELSE 0 END,
       s.payment_status_final, s.had_failed_payment_attempt, s.review_score,
       CONVERT(INT, CONVERT(CHAR(8), s.review_date, 112)),
       s.order_seq,
       CASE WHEN s.order_seq = 1 THEN 1 ELSE 0 END,
       DATEDIFF(DAY, s.prev_order_date, s.order_date),
       CASE WHEN s.next_order_date IS NOT NULL THEN 1 ELSE 0 END,
       DATEDIFF(DAY, s.order_date, s.next_order_date),
       s.has_date_anomaly, s.has_price_issue
FROM seq s;
GO

-- ---------------------------------------------------------------------------
-- 6. fact_order_items  (grain: one row per order line)
-- ---------------------------------------------------------------------------
CREATE TABLE dw.fact_order_items (
    order_id         VARCHAR(20)   NOT NULL REFERENCES dw.fact_orders (order_id),
    order_item_id    INT           NOT NULL,
    product_key      INT           NOT NULL REFERENCES dw.dim_product (product_key),
    seller_key       INT           NOT NULL REFERENCES dw.dim_seller (seller_key),
    quantity         INT           NULL,
    unit_price_local DECIMAL(18,2) NULL,        -- raw value, even if invalid
    discount_pct     DECIMAL(5,2)  NULL,
    line_total_local DECIMAL(18,2) NOT NULL,    -- 0 when the price is invalid
    is_valid_price   BIT           NOT NULL,
    PRIMARY KEY (order_id, order_item_id)
);

INSERT dw.fact_order_items (order_id, order_item_id, product_key, seller_key, quantity,
                            unit_price_local, discount_pct, line_total_local, is_valid_price)
SELECT i.order_id, TRY_CAST(i.order_item_id AS INT), p.product_key, s.seller_key,
       q.qty, q.price, q.disc,
       CASE WHEN q.price > 0 THEN ROUND(q.price * q.qty * (1 - q.disc / 100.0), 0) ELSE 0 END,
       CASE WHEN q.price > 0 THEN 1 ELSE 0 END
FROM stg.order_items i
CROSS APPLY (SELECT TRY_CAST(i.quantity AS INT)                 AS qty,
                    TRY_CAST(i.unit_price_local AS DECIMAL(18,2)) AS price,
                    TRY_CAST(i.discount_pct AS DECIMAL(5,2))    AS disc) q
JOIN dw.dim_product p ON p.product_id = i.product_id
JOIN dw.dim_seller  s ON s.seller_id  = i.seller_id
WHERE EXISTS (SELECT 1 FROM dw.fact_orders f WHERE f.order_id = i.order_id);
GO

-- ---------------------------------------------------------------------------
-- 7. Helpful indexes for the analysis scripts and Power BI import
-- ---------------------------------------------------------------------------
CREATE INDEX ix_fact_orders_customer ON dw.fact_orders (customer_key, order_date);
CREATE INDEX ix_fact_orders_date     ON dw.fact_orders (order_date_key);
CREATE INDEX ix_fact_items_product   ON dw.fact_order_items (product_key);
CREATE INDEX ix_fact_items_seller    ON dw.fact_order_items (seller_key);
GO

-- ============================================================================
-- 8. VERIFY. Compare with the expected values; any mismatch means stop and investigate.
-- ============================================================================
SELECT x.check_name, x.actual, x.expected, CASE WHEN x.actual = x.expected THEN 'OK' ELSE 'CHECK' END AS result
FROM (
    SELECT 'fact_orders rows (= distinct orders)'        AS check_name, (SELECT COUNT(*) FROM dw.fact_orders) AS actual, 100780 AS expected UNION ALL
    SELECT 'fact_order_items rows',                      (SELECT COUNT(*) FROM dw.fact_order_items),        144933 UNION ALL
    SELECT 'dim_customer rows (= unique people)',        (SELECT COUNT(*) FROM dw.dim_customer),             79000 UNION ALL
    SELECT 'dim_customer with unmatched city',           (SELECT COUNT(*) FROM dw.dim_customer WHERE city_key IS NULL), 0 UNION ALL
    SELECT 'orders with date anomaly (flagged)',         (SELECT COUNT(*) FROM dw.fact_orders WHERE has_date_anomaly = 1), 120 UNION ALL
    SELECT 'orders with price issue (flagged)',          (SELECT COUNT(*) FROM dw.fact_orders WHERE has_price_issue = 1), 35 UNION ALL
    SELECT 'orders with payment_status unknown',         (SELECT COUNT(*) FROM dw.fact_orders WHERE payment_status_final = 'unknown'), 90 UNION ALL
    SELECT 'orders with NULL order_total_usd (fx gap)',  (SELECT COUNT(*) FROM dw.fact_orders WHERE order_total_usd IS NULL), 0
) x;

-- Repeat-purchase rate per PERSON. Expected about 19.7 %.
SELECT COUNT(*) AS people,
       SUM(CASE WHEN n >= 2 THEN 1 ELSE 0 END) AS repeat_people,
       CAST(100.0 * SUM(CASE WHEN n >= 2 THEN 1 ELSE 0 END) / COUNT(*) AS DECIMAL(5,2)) AS repeat_rate_pct
FROM (SELECT customer_key, COUNT(*) AS n FROM dw.fact_orders GROUP BY customer_key) t;

-- First look at the story: repeat rate by what happened on the FIRST order
SELECT CASE WHEN order_status = 'failed_delivery' THEN '1 failed delivery'
            WHEN order_status = 'canceled'        THEN '2 canceled'
            WHEN is_late IS NULL                  THEN '3 not measurable'
            WHEN days_late <= 0                   THEN '4 on time'
            WHEN days_late <= 2                   THEN '5 late 1-2 days'
            ELSE                                       '6 late 3+ days' END AS first_order_experience,
       COUNT(*) AS customers,
       CAST(100.0 * AVG(CAST(has_next_order AS FLOAT)) AS DECIMAL(5,1)) AS repeat_rate_pct
FROM dw.fact_orders
WHERE is_first_order = 1
GROUP BY CASE WHEN order_status = 'failed_delivery' THEN '1 failed delivery'
              WHEN order_status = 'canceled'        THEN '2 canceled'
              WHEN is_late IS NULL                  THEN '3 not measurable'
              WHEN days_late <= 0                   THEN '4 on time'
              WHEN days_late <= 2                   THEN '5 late 1-2 days'
              ELSE                                       '6 late 3+ days' END
ORDER BY 1;
