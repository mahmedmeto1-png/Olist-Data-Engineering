/* =====================================================================
   Olist E-Commerce | Gold Layer: Dimension Tables

/* =====================================================================
   0. Staging Inspection
   ===================================================================== */
*/
-- Column data types for all staging tables
SELECT TABLE_NAME, COLUMN_NAME, DATA_TYPE, CHARACTER_MAXIMUM_LENGTH
FROM INFORMATION_SCHEMA.COLUMNS
WHERE TABLE_SCHEMA = 'stg'
ORDER BY TABLE_NAME, ORDINAL_POSITION;

-- Row count for each staging table
SELECT 'orders' AS tbl, COUNT(*) AS n FROM stg.orders
UNION ALL SELECT 'customers', COUNT(*) FROM stg.customers
UNION ALL SELECT 'order_items', COUNT(*) FROM stg.order_items
UNION ALL SELECT 'order_payments', COUNT(*) FROM stg.order_payments
UNION ALL SELECT 'order_reviews', COUNT(*) FROM stg.order_reviews
UNION ALL SELECT 'products', COUNT(*) FROM stg.products
UNION ALL SELECT 'sellers', COUNT(*) FROM stg.sellers
UNION ALL SELECT 'product_category_name_translation', COUNT(*) FROM stg.product_category_name_translation
UNION ALL SELECT 'geolocation', COUNT(*) FROM stg.geolocation;


/* =====================================================================
   1. Geo Lookup (stg.geo_zip)
   ===================================================================== */

-- Create the gold schema if it does not exist
IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = 'gold') EXEC('CREATE SCHEMA gold');

-- ZIP-level lookup: one row per ZIP prefix with median coordinates
IF OBJECT_ID('stg.geo_zip') IS NOT NULL DROP TABLE stg.geo_zip;
CREATE TABLE stg.geo_zip (
    zip_prefix   CHAR(5)       NOT NULL CONSTRAINT PK_geo_zip PRIMARY KEY,
    lat          DECIMAL(9,6)  NOT NULL,
    lng          DECIMAL(9,6)  NOT NULL,
    points_count INT           NOT NULL
);

-- Keep valid coordinates only, then load the median lat/lng per ZIP
-- (ZIP codes are standardized to 5 digits)
;WITH pts AS (
    SELECT DISTINCT z.zip_prefix, v.lat, v.lng
    FROM stg.geolocation g
    CROSS APPLY (SELECT RIGHT('00000' + LTRIM(RTRIM(CAST(g.geolocation_zip_code_prefix AS VARCHAR(10)))), 5) AS zip_prefix) z
    CROSS APPLY (SELECT TRY_CAST(g.geolocation_lat AS FLOAT) AS lat, TRY_CAST(g.geolocation_lng AS FLOAT) AS lng) v
    WHERE z.zip_prefix IS NOT NULL
      AND v.lat BETWEEN -33.75 AND 5.28  -- Brazil bounding box (including remote islands)
      AND v.lng BETWEEN -73.99 AND -28.84
),
med AS (
    SELECT zip_prefix,
           PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY lat) OVER (PARTITION BY zip_prefix) AS lat_med,
           PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY lng) OVER (PARTITION BY zip_prefix) AS lng_med,
           COUNT(*) OVER (PARTITION BY zip_prefix) AS points_count
    FROM pts
)
INSERT INTO stg.geo_zip (zip_prefix, lat, lng, points_count)
SELECT DISTINCT zip_prefix, CAST(lat_med AS DECIMAL(9,6)), CAST(lng_med AS DECIMAL(9,6)), points_count
FROM med;

-- Verify geo_zip: lookup rows vs. distinct ZIPs in the raw data
SELECT (SELECT COUNT(*) FROM stg.geo_zip) AS geo_zip_rows,
       (SELECT COUNT(DISTINCT RIGHT('00000' + LTRIM(RTRIM(CAST(geolocation_zip_code_prefix AS VARCHAR(10)))), 5))
          FROM stg.geolocation) AS zips_in_raw;


/* =====================================================================
   2. DimCustomer
   ===================================================================== */

-- Create the customer dimension
IF OBJECT_ID('gold.DimCustomer') IS NOT NULL DROP TABLE gold.DimCustomer;
CREATE TABLE gold.DimCustomer (
    CustomerKey      INT          IDENTITY(1,1) NOT NULL CONSTRAINT PK_DimCustomer PRIMARY KEY,
    CustomerID       CHAR(32)     NOT NULL CONSTRAINT UQ_DimCustomer_CustomerID UNIQUE,
    CustomerUniqueID CHAR(32)     NOT NULL,
    ZipCodePrefix    CHAR(5)      NULL,
    City             VARCHAR(100) NULL,
    State            CHAR(2)      NULL,
    Latitude         DECIMAL(9,6) NULL,
    Longitude        DECIMAL(9,6) NULL
);

-- Load customers: trim and standardize text, pad ZIP codes, attach coordinates
INSERT INTO gold.DimCustomer (CustomerID, CustomerUniqueID, ZipCodePrefix, City, State, Latitude, Longitude)
SELECT k.cid, k.uid, z.zip_prefix,
       NULLIF(LOWER(LTRIM(RTRIM(c.customer_city))), ''),
       UPPER(LTRIM(RTRIM(c.customer_state))),
       g.lat, g.lng
FROM stg.customers c
CROSS APPLY (SELECT LOWER(LTRIM(RTRIM(c.customer_id))) AS cid,
                    LOWER(LTRIM(RTRIM(c.customer_unique_id))) AS uid) k
CROSS APPLY (SELECT RIGHT('00000' + LTRIM(RTRIM(CAST(c.customer_zip_code_prefix AS VARCHAR(10)))), 5) AS zip_prefix) z
LEFT JOIN stg.geo_zip g ON g.zip_prefix = z.zip_prefix  -- one row per ZIP, so no row duplication
WHERE k.cid IS NOT NULL AND k.uid IS NOT NULL
ORDER BY k.cid;

-- Verify DimCustomer: total rows, unique customers, rows without coordinates
SELECT COUNT(*)                                             AS rows_total,
       COUNT(DISTINCT CustomerUniqueID)                     AS real_customers,
       SUM(CASE WHEN Latitude IS NULL THEN 1 ELSE 0 END)    AS without_lat_lng
FROM gold.DimCustomer;


/* =====================================================================
   3. DimSeller
   ===================================================================== */

-- City correction map for dirty seller city values
-- (NULL means the raw value is not a valid city)
IF OBJECT_ID('stg.seller_city_fix') IS NOT NULL DROP TABLE stg.seller_city_fix;
CREATE TABLE stg.seller_city_fix (raw_city NVARCHAR(100) NOT NULL, clean_city VARCHAR(100) NULL);
INSERT INTO stg.seller_city_fix (raw_city, clean_city) VALUES
    (N'04482255', NULL),
    (N'andira-pr', 'andira'),
    (N'arraial d''ajuda (porto seguro)', 'arraial d''ajuda'),
    (N'auriflama/sp', 'auriflama'),
    (N'barbacena/ minas gerais', 'barbacena'),
    (N'carapicuiba / sao paulo', 'carapicuiba'),
    (N'cariacica / es', 'cariacica'),
    (N'ferraz de  vasconcelos', 'ferraz de vasconcelos'),
    (N'jacarei / sao paulo', 'jacarei'),
    (N'lages - sc', 'lages'),
    (N'maua/sao paulo', 'maua'),
    (N'mogi das cruzes / sp', 'mogi das cruzes'),
    (N'novo hamburgo, rio grande do sul, brasil', 'novo hamburgo'),
    (N'pinhais/pr', 'pinhais'),
    (N'ribeirao preto / sao paulo', 'ribeirao preto'),
    (N'rio de janeiro / rio de janeiro', 'rio de janeiro'),
    (N'rio de janeiro \rio de janeiro', 'rio de janeiro'),
    (N'rio de janeiro, rio de janeiro, brasil', 'rio de janeiro'),
    (N'santa barbara d?oeste', 'santa barbara d''oeste'),
    (N'santa barbara d' + NCHAR(180) + N'oeste', 'santa barbara d''oeste'),
    (N'santo andre/sao paulo', 'santo andre'),
    (N'sao  jose dos pinhais', 'sao jose dos pinhais'),
    (N'sao  paulo', 'sao paulo'),
    (N'sao paulo - sp', 'sao paulo'),
    (N'sao paulo / sao paulo', 'sao paulo'),
    (N'sao sebastiao da grama/sp', 'sao sebastiao da grama'),
    (N'sa?o paulo', 'sao paulo'),
    (N'sa' + NCHAR(771) + N'o paulo', 'sao paulo'),
    (N's' + NCHAR(227) + N'o paulo', 'sao paulo'),
    (N'sbc', 'sao bernardo do campo'),
    (N'sbc/sp', 'sao bernardo do campo'),
    (N'sp', 'sao paulo'),
    (N'sp / sp', 'sao paulo'),
    (N'vendas@creditparts.com.br', NULL);

-- Create the seller dimension
IF OBJECT_ID('gold.DimSeller') IS NOT NULL DROP TABLE gold.DimSeller;
CREATE TABLE gold.DimSeller (
    SellerKey     INT          IDENTITY(1,1) NOT NULL CONSTRAINT PK_DimSeller PRIMARY KEY,
    SellerID      CHAR(32)     NOT NULL CONSTRAINT UQ_DimSeller_SellerID UNIQUE,
    ZipCodePrefix CHAR(5)      NULL,
    City          VARCHAR(100) NULL,
    State         CHAR(2)      NULL,
    Latitude      DECIMAL(9,6) NULL,
    Longitude     DECIMAL(9,6) NULL
);

-- Load sellers: apply city corrections and attach coordinates
INSERT INTO gold.DimSeller (SellerID, ZipCodePrefix, City, State, Latitude, Longitude)
SELECT k.sid, z.zip_prefix,
       CASE WHEN fx.matched = 1 THEN fx.clean_city ELSE k.city_l END,  -- corrected city (may be NULL) or the lower-cased original
       UPPER(LTRIM(RTRIM(s.seller_state))),
       g.lat, g.lng
FROM stg.sellers s
CROSS APPLY (SELECT LOWER(LTRIM(RTRIM(s.seller_id))) AS sid,
                    NULLIF(LOWER(LTRIM(RTRIM(s.seller_city))), '') AS city_l) k
CROSS APPLY (SELECT RIGHT('00000' + LTRIM(RTRIM(CAST(s.seller_zip_code_prefix AS VARCHAR(10)))), 5) AS zip_prefix) z
OUTER APPLY (SELECT TOP (1) 1 AS matched, f.clean_city
             FROM stg.seller_city_fix f WHERE f.raw_city = k.city_l) fx  -- TOP (1) prevents row duplication
LEFT JOIN stg.geo_zip g ON g.zip_prefix = z.zip_prefix
WHERE k.sid IS NOT NULL
ORDER BY k.sid;

-- Verify DimSeller: total rows, rows without coordinates, rows without city
SELECT COUNT(*)                                             AS rows_total,
       SUM(CASE WHEN Latitude IS NULL THEN 1 ELSE 0 END)    AS without_lat_lng,
       SUM(CASE WHEN City IS NULL THEN 1 ELSE 0 END)        AS city_null
FROM gold.DimSeller;

-- Verify DimSeller cities: no characters outside a-z, 0-9, space, ' and -
-- Expected: 0 rows
SELECT City, COUNT(*) AS n FROM gold.DimSeller
WHERE City COLLATE Latin1_General_BIN LIKE '%[^a-z0-9 ''-]%'
GROUP BY City;
-- Same city check for DimCustomer (expected: 0 rows)
SELECT City, COUNT(*) AS n FROM gold.DimCustomer
WHERE City COLLATE Latin1_General_BIN LIKE '%[^a-z0-9 ''-]%'
GROUP BY City;


/* =====================================================================
   4. DimProduct
   ===================================================================== */

-- Create the product dimension
IF OBJECT_ID('gold.DimProduct') IS NOT NULL DROP TABLE gold.DimProduct;
CREATE TABLE gold.DimProduct (
    ProductKey      INT          IDENTITY(1,1) NOT NULL CONSTRAINT PK_DimProduct PRIMARY KEY,
    ProductID       CHAR(32)     NOT NULL CONSTRAINT UQ_DimProduct_ProductID UNIQUE,
    CategoryName    VARCHAR(100) NULL,
    CategoryEnglish VARCHAR(100) NULL,
    WeightG         INT          NULL,
    LengthCm        INT          NULL,
    HeightCm        INT          NULL,
    WidthCm         INT          NULL,
    VolumeCm3       INT          NULL
);

-- Load products: translate category names, clean measurements (zero weight = NULL),
-- and compute volume as length x height x width
INSERT INTO gold.DimProduct (ProductID, CategoryName, CategoryEnglish, WeightG, LengthCm, HeightCm, WidthCm, VolumeCm3)
SELECT k.pid,
       COALESCE(k.cat, 'unknown'),
       COALESCE(t.product_category_name_english,
                CASE k.cat WHEN 'pc_gamer' THEN 'pc_gamer'
                           WHEN 'portateis_cozinha_e_preparadores_de_alimentos' THEN 'portable_kitchen_and_food_preparers' END,
                'unknown'),
       CASE WHEN n.w > 0 THEN n.w END,
       n.l, n.h, n.wd,
       CASE WHEN n.l IS NOT NULL AND n.h IS NOT NULL AND n.wd IS NOT NULL
            THEN CAST(CAST(n.l AS BIGINT) * n.h * n.wd AS INT) END
FROM stg.products p
CROSS APPLY (SELECT LOWER(LTRIM(RTRIM(p.product_id))) AS pid,
                    NULLIF(LOWER(LTRIM(RTRIM(p.product_category_name))), '') AS cat) k
CROSS APPLY (SELECT TRY_CAST(TRY_CAST(p.product_weight_g  AS FLOAT) AS INT) AS w,
                    TRY_CAST(TRY_CAST(p.product_length_cm AS FLOAT) AS INT) AS l,
                    TRY_CAST(TRY_CAST(p.product_height_cm AS FLOAT) AS INT) AS h,
                    TRY_CAST(TRY_CAST(p.product_width_cm  AS FLOAT) AS INT) AS wd) n
LEFT JOIN stg.product_category_name_translation t
       ON LOWER(LTRIM(RTRIM(t.product_category_name))) = k.cat
WHERE k.pid IS NOT NULL
ORDER BY k.pid;

-- Verify DimProduct: unknown or untranslated categories, missing weight and volume
SELECT COUNT(*)                                                                   AS rows_total,
       SUM(CASE WHEN CategoryName = 'unknown' THEN 1 ELSE 0 END)                  AS category_unknown,
       SUM(CASE WHEN CategoryEnglish = 'unknown' AND CategoryName <> 'unknown' THEN 1 ELSE 0 END) AS untranslated,
       SUM(CASE WHEN WeightG IS NULL THEN 1 ELSE 0 END)                           AS weight_null,
       SUM(CASE WHEN VolumeCm3 IS NULL THEN 1 ELSE 0 END)                         AS volume_null
FROM gold.DimProduct;


/* =====================================================================
   5. DimDate
   ===================================================================== */

-- Create the date dimension
IF OBJECT_ID('gold.DimDate') IS NOT NULL DROP TABLE gold.DimDate;
CREATE TABLE gold.DimDate (
    DateKey      INT         NOT NULL CONSTRAINT PK_DimDate PRIMARY KEY,
    FullDate     DATE        NOT NULL CONSTRAINT UQ_DimDate_FullDate UNIQUE,
    [DayOfMonth] INT         NULL,
    MonthNumber  INT         NULL,
    MonthName    VARCHAR(20) NULL,
    [Quarter]    INT         NULL,
    YearNumber   INT         NULL,
    [DayOfWeek]  INT         NULL,
    DayName      VARCHAR(20) NULL,
    WeekOfYear   INT         NULL,
    IsWeekend    BIT         NULL
);

-- Calendar range: Jan 1 of the first purchase year to Dec 31 of the last order/delivery year
DECLARE @start DATE, @end DATE;
SELECT @start = DATEFROMPARTS(YEAR(MIN(x.p)), 1, 1),
       @end   = DATEFROMPARTS(YEAR(MAX(x.m)), 12, 31)
FROM (
    SELECT TRY_CONVERT(DATETIME2, o.order_purchase_timestamp) AS p,
           (SELECT MAX(v.d) FROM (VALUES (TRY_CONVERT(DATETIME2, o.order_purchase_timestamp)),
                                         (TRY_CONVERT(DATETIME2, o.order_delivered_customer_date)),
                                         (TRY_CONVERT(DATETIME2, o.order_estimated_delivery_date))) AS v(d)) AS m
    FROM stg.orders o
) x;

-- Generate one row per day, including ISO weekday and ISO week number
INSERT INTO gold.DimDate (DateKey, FullDate, [DayOfMonth], MonthNumber, MonthName, [Quarter], YearNumber, [DayOfWeek], DayName, WeekOfYear, IsWeekend)
SELECT CONVERT(INT, CONVERT(CHAR(8), d.FullDate, 112)),  -- DateKey format: YYYYMMDD
       d.FullDate,
       DAY(d.FullDate),
       MONTH(d.FullDate),
       CHOOSE(MONTH(d.FullDate), 'January','February','March','April','May','June','July','August','September','October','November','December'),
       DATEPART(QUARTER, d.FullDate),
       YEAR(d.FullDate),
       w.iso_dow,
       CHOOSE(w.iso_dow, 'Monday','Tuesday','Wednesday','Thursday','Friday','Saturday','Sunday'),
       DATEPART(ISO_WEEK, d.FullDate),
       CASE WHEN w.iso_dow >= 6 THEN 1 ELSE 0 END
FROM (SELECT TOP (DATEDIFF(DAY, @start, @end) + 1)
             DATEADD(DAY, ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) - 1, @start) AS FullDate
      FROM sys.all_objects a CROSS JOIN sys.all_objects b) d
CROSS APPLY (SELECT ((DATEPART(WEEKDAY, d.FullDate) + @@DATEFIRST - 2) % 7) + 1 AS iso_dow) w;

-- Verify DimDate: total days, date range, weekend days
SELECT COUNT(*) AS rows_total,
       MIN(FullDate) AS first_day,
       MAX(FullDate) AS last_day,
       SUM(CAST(IsWeekend AS INT)) AS weekend_days
FROM gold.DimDate;

-- Verify DimDate ISO logic (weekday number and ISO week)
-- Expected: 2016-01-01 Friday (5), weekend 0, week 53
--           2018-01-01 Monday (1), weekend 0, week 1
--           2018-12-31 Monday (1), weekend 0, week 1
SELECT FullDate, DayName, [DayOfWeek], IsWeekend, WeekOfYear
FROM gold.DimDate
WHERE FullDate IN ('2016-01-01', '2018-01-01', '2018-12-31')
ORDER BY FullDate;


/* =====================================================================
   6. DimOrderDetails
   ===================================================================== */

-- Create the order details dimension (one row per order)
IF OBJECT_ID('gold.DimOrderDetails') IS NOT NULL DROP TABLE gold.DimOrderDetails;
CREATE TABLE gold.DimOrderDetails (
    OrderDetailsKey     INT         IDENTITY(1,1) NOT NULL CONSTRAINT PK_DimOrderDetails PRIMARY KEY,
    OrderID             CHAR(32)    NOT NULL CONSTRAINT UQ_DimOrderDetails_OrderID UNIQUE,
    OrderStatus         VARCHAR(20) NOT NULL,
    PaymentType         VARCHAR(20) NOT NULL,
    PaymentInstallments INT         NULL,
    PaymentCount        TINYINT     NOT NULL
);

-- Keep the main payment per order (highest value) and count all payments
;WITH pay AS (
    SELECT LOWER(LTRIM(RTRIM(order_id)))                            AS order_id,
           LOWER(LTRIM(RTRIM(payment_type)))                        AS payment_type,
           TRY_CAST(TRY_CAST(payment_sequential   AS FLOAT) AS INT) AS seq,
           TRY_CAST(payment_value AS DECIMAL(12,2))                 AS val,
           TRY_CAST(TRY_CAST(payment_installments AS FLOAT) AS INT) AS inst
    FROM stg.order_payments
),
ranked AS (
    SELECT order_id, payment_type, inst,
           ROW_NUMBER() OVER (PARTITION BY order_id ORDER BY val DESC, seq ASC) AS rn,
           COUNT(*)     OVER (PARTITION BY order_id)                            AS pay_count
    FROM pay
)
INSERT INTO gold.DimOrderDetails (OrderID, OrderStatus, PaymentType, PaymentInstallments, PaymentCount)
SELECT k.oid,
       COALESCE(NULLIF(LOWER(LTRIM(RTRIM(o.order_status))), ''), 'unknown'),
       CASE WHEN r.payment_type IS NULL OR r.payment_type = 'not_defined' THEN 'unknown' ELSE r.payment_type END,
       CASE WHEN r.payment_type = 'credit_card' AND r.inst = 0 THEN 1 ELSE r.inst END,
       COALESCE(r.pay_count, 0)
FROM stg.orders o
CROSS APPLY (SELECT LOWER(LTRIM(RTRIM(o.order_id))) AS oid) k
LEFT JOIN ranked r ON r.order_id = k.oid AND r.rn = 1
WHERE k.oid IS NOT NULL
ORDER BY k.oid;

-- NOTE: This block repeats the DimOrderDetails build above (same logic)
-- Create the order details dimension (one row per order)
IF OBJECT_ID('gold.DimOrderDetails') IS NOT NULL DROP TABLE gold.DimOrderDetails;
CREATE TABLE gold.DimOrderDetails (
    OrderDetailsKey     INT         IDENTITY(1,1) NOT NULL CONSTRAINT PK_DimOrderDetails PRIMARY KEY,
    OrderID             CHAR(32)    NOT NULL CONSTRAINT UQ_DimOrderDetails_OrderID UNIQUE,
    OrderStatus         VARCHAR(20) NOT NULL,
    PaymentType         VARCHAR(20) NOT NULL,
    PaymentInstallments INT         NULL,
    PaymentCount        TINYINT     NOT NULL
);

-- Keep the main payment per order (highest value) and count all payments
;WITH pay AS (
    SELECT LOWER(LTRIM(RTRIM(order_id)))                            AS order_id,
           LOWER(LTRIM(RTRIM(payment_type)))                        AS payment_type,
           TRY_CAST(TRY_CAST(payment_sequential   AS FLOAT) AS INT) AS seq,
           TRY_CAST(payment_value AS DECIMAL(12,2))                 AS val,
           TRY_CAST(TRY_CAST(payment_installments AS FLOAT) AS INT) AS inst
    FROM stg.order_payments
),
ranked AS (
    SELECT order_id, payment_type, inst,
           ROW_NUMBER() OVER (PARTITION BY order_id ORDER BY val DESC, seq ASC) AS rn,
           COUNT(*)     OVER (PARTITION BY order_id)                            AS pay_count
    FROM pay
)
INSERT INTO gold.DimOrderDetails (OrderID, OrderStatus, PaymentType, PaymentInstallments, PaymentCount)
SELECT k.oid,
       COALESCE(NULLIF(LOWER(LTRIM(RTRIM(o.order_status))), ''), 'unknown'),
       CASE WHEN r.payment_type IS NULL OR r.payment_type = 'not_defined' THEN 'unknown' ELSE r.payment_type END,
       CASE WHEN r.payment_type = 'credit_card' AND r.inst = 0 THEN 1 ELSE r.inst END,
       COALESCE(r.pay_count, 0)
FROM stg.orders o
CROSS APPLY (SELECT LOWER(LTRIM(RTRIM(o.order_id))) AS oid) k
LEFT JOIN ranked r ON r.order_id = k.oid AND r.rn = 1
WHERE k.oid IS NOT NULL
ORDER BY k.oid;

-- Verify DimOrderDetails: totals, multi-payment orders, orders without payment, null installments
SELECT COUNT(*)                                                  AS rows_total,
       SUM(CASE WHEN PaymentCount > 1 THEN 1 ELSE 0 END)         AS multi_payment_orders,
       SUM(CASE WHEN PaymentCount = 0 THEN 1 ELSE 0 END)         AS no_payment_orders,
       SUM(CASE WHEN PaymentInstallments IS NULL THEN 1 ELSE 0 END) AS installments_null,
       SUM(CAST(PaymentCount AS INT))                            AS total_payments
FROM gold.DimOrderDetails;

-- Verify DimOrderDetails: order count by payment type
SELECT PaymentType, COUNT(*) AS orders FROM gold.DimOrderDetails GROUP BY PaymentType ORDER BY orders DESC;

/* =====================================================================
   7. Final Check
   ===================================================================== */
-- Row count for each dimension table
SELECT 'DimDate' AS tbl, COUNT(*) AS n FROM gold.DimDate
UNION ALL SELECT 'DimCustomer',     COUNT(*) FROM gold.DimCustomer
UNION ALL SELECT 'DimSeller',       COUNT(*) FROM gold.DimSeller
UNION ALL SELECT 'DimProduct',      COUNT(*) FROM gold.DimProduct
UNION ALL SELECT 'DimOrderDetails', COUNT(*) FROM gold.DimOrderDetails;
