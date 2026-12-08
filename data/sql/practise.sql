SELECT COUNT(*) AS orders FROM dw.fact_orders;

SELECT order_status, COUNT(*) AS orders
FROM dw.fact_orders
GROUP BY order_status
ORDER BY orders DESC;

-- Lesson 3: orders and revenue by month (USD)
SELECT d.year_month,
       COUNT(*) AS orders,
       ROUND(SUM(f.order_total_usd), 0) AS revenue_usd
FROM dw.fact_orders AS f
JOIN dw.dim_date    AS d ON d.date_key = f.order_date_key
WHERE f.order_status NOT IN ('canceled', 'failed_delivery')
GROUP BY d.year_month
ORDER BY d.year_month;

-- Lesson 4: repeat rate by payment method of the FIRST order
SELECT pm.payment_method,
       COUNT(*) AS first_orders,
       CAST(100.0 * AVG(CAST(f.has_next_order AS FLOAT)) AS DECIMAL(5,1)) AS repeat_rate_pct
FROM dw.fact_orders AS f
JOIN dw.dim_payment_method AS pm ON pm.payment_method_key = f.payment_method_key
WHERE f.is_first_order = 1
  AND f.order_date < '2025-07-01'
GROUP BY pm.payment_method
ORDER BY repeat_rate_pct DESC;

-- Lesson 5: repeat rate by city tier of the FIRST order
SELECT c.city_tier,
       COUNT(*) AS first_orders,
       CAST(100.0 * AVG(CAST(f.has_next_order AS FLOAT)) AS DECIMAL(5,1)) AS repeat_rate_pct
FROM dw.fact_orders AS f
JOIN dw.dim_city AS c ON c.city_key = f.city_key
WHERE f.is_first_order = 1
  AND f.order_date < '2025-07-01'
GROUP BY c.city_tier
ORDER BY repeat_rate_pct DESC;

-- Lesson 6: repeat rate by what happened on the FIRST order
SELECT experience,
       COUNT(*) AS first_orders,
       CAST(100.0 * AVG(CAST(has_next_order AS FLOAT)) AS DECIMAL(5,1)) AS repeat_rate_pct
FROM (
    SELECT has_next_order,
           CASE WHEN order_status = 'failed_delivery' THEN '1 failed delivery'
                WHEN order_status = 'canceled'        THEN '2 canceled'
                WHEN is_late IS NULL                  THEN '3 not measurable'
                WHEN days_late <= 0                   THEN '4 on time'
                WHEN days_late <= 2                   THEN '5 late 1-2 days'
                ELSE                                       '6 late 3+ days'
           END AS experience
    FROM dw.fact_orders
    WHERE is_first_order = 1
      AND order_date < '2025-07-01'
) AS x
GROUP BY experience
ORDER BY experience;

-- Lesson 7: failed delivery rate by payment method (all orders)
SELECT pm.payment_method,
       COUNT(*) AS orders,
       CAST(100.0 * AVG(CAST(f.is_failed_delivery AS FLOAT)) AS DECIMAL(5,1)) AS failed_rate_pct
FROM dw.fact_orders AS f
JOIN dw.dim_payment_method AS pm ON pm.payment_method_key = f.payment_method_key
WHERE f.order_status NOT IN ('canceled', 'processing', 'in_transit')
GROUP BY pm.payment_method
ORDER BY failed_rate_pct DESC;

-- Lesson 8: repeat rate, COD vs prepaid, within each delivery outcome
SELECT x.experience,
       x.payment_type,
       COUNT(*) AS first_orders,
       CAST(100.0 * AVG(CAST(x.has_next_order AS FLOAT)) AS DECIMAL(5,1)) AS repeat_rate_pct
FROM (
    SELECT f.has_next_order,
           CASE WHEN pm.is_prepaid = 1 THEN 'Prepaid' ELSE 'COD' END AS payment_type,
           CASE WHEN f.order_status = 'failed_delivery' THEN '1 failed delivery'
                WHEN f.is_late = 1                      THEN '2 late'
                WHEN f.is_late = 0                      THEN '3 on time'
           END AS experience
    FROM dw.fact_orders AS f
    JOIN dw.dim_payment_method AS pm ON pm.payment_method_key = f.payment_method_key
    WHERE f.is_first_order = 1
      AND f.order_date < '2025-07-01'
      AND (f.order_status = 'failed_delivery' OR f.is_late IS NOT NULL)
) AS x
GROUP BY x.experience, x.payment_type
ORDER BY x.experience, x.payment_type;

-- Lesson 9: repeat rate by month of FIRST order (cohorts)
SELECT d.year_month,
       COUNT(*) AS first_orders,
       CAST(100.0 * AVG(CAST(f.has_next_order AS FLOAT)) AS DECIMAL(5,1)) AS repeat_rate_pct
FROM dw.fact_orders AS f
JOIN dw.dim_date AS d ON d.date_key = f.order_date_key
WHERE f.is_first_order = 1
  AND f.order_date < '2025-07-01'
GROUP BY d.year_month
ORDER BY d.year_month;

-- Lesson 10: repeat rate for first orders by shopping period
SELECT CASE WHEN d.is_black_friday_window = 1 THEN 'Black Friday window'
            WHEN d.is_december_peak = 1       THEN 'December peak (10-24 Dec)'
            ELSE                                   'Normal days' END AS shopping_period,
       COUNT(*) AS first_orders,
       CAST(100.0 * AVG(CAST(f.has_next_order AS FLOAT)) AS DECIMAL(5,1)) AS repeat_rate_pct
FROM dw.fact_orders AS f
JOIN dw.dim_date AS d ON d.date_key = f.order_date_key
WHERE f.is_first_order = 1
  AND f.order_date < '2025-07-01'
GROUP BY CASE WHEN d.is_black_friday_window = 1 THEN 'Black Friday window'
              WHEN d.is_december_peak = 1       THEN 'December peak (10-24 Dec)'
              ELSE                                   'Normal days' END
ORDER BY repeat_rate_pct DESC;

-- Lesson 11: delivery performance by shopping period (all years)
SELECT CASE WHEN d.is_black_friday_window = 1 THEN 'Black Friday window'
            WHEN d.is_december_peak = 1       THEN 'December peak (10-24 Dec)'
            ELSE                                   'Normal days' END AS shopping_period,
       COUNT(*) AS measurable_orders,
       CAST(100.0 * AVG(CAST(f.is_late AS FLOAT)) AS DECIMAL(5,1)) AS late_rate_pct,
       CAST(AVG(CAST(f.days_to_ship AS FLOAT)) AS DECIMAL(4,2))   AS avg_days_to_ship
FROM dw.fact_orders AS f
JOIN dw.dim_date AS d ON d.date_key = f.order_date_key
WHERE f.is_late IS NOT NULL
GROUP BY CASE WHEN d.is_black_friday_window = 1 THEN 'Black Friday window'
              WHEN d.is_december_peak = 1       THEN 'December peak (10-24 Dec)'
              ELSE                                   'Normal days' END
ORDER BY late_rate_pct DESC;

-- Lesson 12: cohort retention by months since first order
WITH first_orders AS (
    SELECT customer_key,
           DATEFROMPARTS(YEAR(order_date), MONTH(order_date), 1) AS cohort_month
    FROM dw.fact_orders
    WHERE is_first_order = 1
),
activity AS (
    SELECT fo.cohort_month,
           f.customer_key,
           DATEDIFF(MONTH, fo.cohort_month,
                    DATEFROMPARTS(YEAR(f.order_date), MONTH(f.order_date), 1)) AS months_since
    FROM dw.fact_orders AS f
    JOIN first_orders AS fo ON fo.customer_key = f.customer_key
)
SELECT cohort_month,
       COUNT(DISTINCT CASE WHEN months_since = 0 THEN customer_key END) AS cohort_size,
       CAST(100.0 * COUNT(DISTINCT CASE WHEN months_since = 1 THEN customer_key END)
            / NULLIF(COUNT(DISTINCT CASE WHEN months_since = 0 THEN customer_key END), 0) AS DECIMAL(5,1)) AS month_1_pct,
       CAST(100.0 * COUNT(DISTINCT CASE WHEN months_since = 2 THEN customer_key END)
            / NULLIF(COUNT(DISTINCT CASE WHEN months_since = 0 THEN customer_key END), 0) AS DECIMAL(5,1)) AS month_2_pct,
       CAST(100.0 * COUNT(DISTINCT CASE WHEN months_since = 3 THEN customer_key END)
            / NULLIF(COUNT(DISTINCT CASE WHEN months_since = 0 THEN customer_key END), 0) AS DECIMAL(5,1)) AS month_3_pct,
       CAST(100.0 * COUNT(DISTINCT CASE WHEN months_since = 6 THEN customer_key END)
            / NULLIF(COUNT(DISTINCT CASE WHEN months_since = 0 THEN customer_key END), 0) AS DECIMAL(5,1)) AS month_6_pct
FROM activity
WHERE cohort_month <= '2025-06-01'
GROUP BY cohort_month
ORDER BY cohort_month;

-- Lesson 13: delivery performance by city
SELECT c.city, c.city_tier,
       COUNT(*) AS orders,
       CAST(100.0 * AVG(CAST(f.is_late AS FLOAT)) AS DECIMAL(5,1))            AS late_rate_pct,
       CAST(100.0 * AVG(CAST(f.is_failed_delivery AS FLOAT)) AS DECIMAL(5,1)) AS failed_rate_pct
FROM dw.fact_orders AS f
JOIN dw.dim_city AS c ON c.city_key = f.city_key
WHERE f.order_status NOT IN ('canceled', 'processing', 'in_transit')
GROUP BY c.city, c.city_tier
ORDER BY late_rate_pct DESC;

-- Lesson 14: late rate by cross-border and new-seller flags
SELECT f.is_cross_border,
       f.has_new_seller,
       COUNT(*) AS orders,
       CAST(100.0 * AVG(CAST(f.is_late AS FLOAT)) AS DECIMAL(5,1)) AS late_rate_pct
FROM dw.fact_orders AS f
WHERE f.is_late IS NOT NULL
GROUP BY f.is_cross_border, f.has_new_seller
ORDER BY late_rate_pct DESC;


