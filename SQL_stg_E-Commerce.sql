/* =====================================================================
   Olist E-Commerce | Staging Layer (stg)
   Purpose : Create staging tables, validate loaded data, and profile
             data quality before building the warehouse.
   ===================================================================== */


/* =====================================================================
   1. Schema Setup
   ===================================================================== */

-- Create the staging schema if it does not exist
IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = 'stg')
    EXEC('CREATE SCHEMA stg');


/* =====================================================================
   2. Staging Tables
   ===================================================================== */

-- Customers: one row per customer_id
DROP TABLE IF EXISTS stg.customers;
CREATE TABLE stg.customers (
    customer_id               VARCHAR(32)   NOT NULL,
    customer_unique_id        VARCHAR(32)   NULL,
    customer_zip_code_prefix  CHAR(5)       NULL,
    customer_city             NVARCHAR(100) NULL,
    customer_state            CHAR(2)       NULL
);

-- Geolocation: coordinates by ZIP prefix (contains duplicates)
DROP TABLE IF EXISTS stg.geolocation;
CREATE TABLE stg.geolocation (
    geolocation_zip_code_prefix  CHAR(5)       NULL,
    geolocation_lat              DECIMAL(9,6)  NULL,
    geolocation_lng              DECIMAL(9,6)  NULL,
    geolocation_city             NVARCHAR(100) NULL,
    geolocation_state            CHAR(2)       NULL
);

-- Order items: one row per item within an order
DROP TABLE IF EXISTS stg.order_items;
CREATE TABLE stg.order_items (
    order_id             VARCHAR(32)   NOT NULL,
    order_item_id        INT           NOT NULL,
    product_id           VARCHAR(32)   NULL,
    seller_id            VARCHAR(32)   NULL,
    shipping_limit_date  DATETIME2(0)  NULL,
    price                DECIMAL(10,2) NULL,
    freight_value        DECIMAL(10,2) NULL
);

-- Order payments: one row per payment (an order can have several)
DROP TABLE IF EXISTS stg.order_payments;
CREATE TABLE stg.order_payments (
    order_id               VARCHAR(32)   NOT NULL,
    payment_sequential     INT           NOT NULL,
    payment_type           VARCHAR(20)   NULL,
    payment_installments   INT           NULL,
    payment_value          DECIMAL(10,2) NULL
);

-- Order reviews: customer ratings and comments
DROP TABLE IF EXISTS stg.order_reviews;
CREATE TABLE stg.order_reviews (
    review_id                VARCHAR(32)   NOT NULL,
    order_id                 VARCHAR(32)   NOT NULL,
    review_score             INT           NULL,
    review_comment_title     NVARCHAR(MAX) NULL,
    review_comment_message   NVARCHAR(MAX) NULL,
    review_creation_date     DATETIME2(0)  NULL,
    review_answer_timestamp  DATETIME2(0)  NULL
);

-- Orders: order header with status and lifecycle timestamps
DROP TABLE IF EXISTS stg.orders;
CREATE TABLE stg.orders (
    order_id                       VARCHAR(32)  NOT NULL,
    customer_id                    VARCHAR(32)  NULL,
    order_status                   VARCHAR(20)  NULL,
    order_purchase_timestamp       DATETIME2(0) NULL,
    order_approved_at              DATETIME2(0) NULL,
    order_delivered_carrier_date   DATETIME2(0) NULL,
    order_delivered_customer_date  DATETIME2(0) NULL,
    order_estimated_delivery_date  DATETIME2(0) NULL
);

-- Category translation: Portuguese to English category names
DROP TABLE IF EXISTS stg.product_category_name_translation;
CREATE TABLE stg.product_category_name_translation (
    product_category_name          VARCHAR(100) NOT NULL,
    product_category_name_english  VARCHAR(100) NULL
);

-- Products: product attributes and dimensions
DROP TABLE IF EXISTS stg.products;
CREATE TABLE stg.products (
    product_id                   VARCHAR(32)  NOT NULL,
    product_category_name        VARCHAR(100) NULL,
    product_name_length          INT          NULL,
    product_description_length   INT          NULL,
    product_photos_qty           INT          NULL,
    product_weight_g             INT          NULL,
    product_length_cm            INT          NULL,
    product_height_cm            INT          NULL,
    product_width_cm             INT          NULL
);

-- Sellers: seller location details
DROP TABLE IF EXISTS stg.sellers;
CREATE TABLE stg.sellers (
    seller_id               VARCHAR(32)   NOT NULL,
    seller_zip_code_prefix  CHAR(5)       NULL,
    seller_city             NVARCHAR(100) NULL,
    seller_state            CHAR(2)       NULL
);


/* =====================================================================
   3. Load Validation
   ===================================================================== */

-- Compare loaded row counts with the expected counts from the source files
WITH c AS (
    SELECT 'customers' AS table_name, COUNT(*) AS rows_in_sql, 99441 AS expected FROM stg.customers
    UNION ALL SELECT 'geolocation', COUNT(*), 738299 FROM stg.geolocation
    UNION ALL SELECT 'order_items', COUNT(*), 112650 FROM stg.order_items
    UNION ALL SELECT 'order_payments', COUNT(*), 103886 FROM stg.order_payments
    UNION ALL SELECT 'order_reviews', COUNT(*), 99224 FROM stg.order_reviews
    UNION ALL SELECT 'orders', COUNT(*), 99441 FROM stg.orders
    UNION ALL SELECT 'product_category_name_translation', COUNT(*), 74 FROM stg.product_category_name_translation
    UNION ALL SELECT 'products', COUNT(*), 32951 FROM stg.products
    UNION ALL SELECT 'sellers', COUNT(*), 3095 FROM stg.sellers
)
SELECT *, CASE WHEN rows_in_sql = expected THEN 'OK' ELSE 'MISMATCH' END AS status
FROM c;

-- Row counts per table from system metadata (faster than COUNT(*))
SELECT s.name AS schema_name, t.name AS table_name, SUM(p.rows) AS row_count
FROM sys.tables t
JOIN sys.schemas s ON s.schema_id = t.schema_id
JOIN sys.partitions p ON p.object_id = t.object_id AND p.index_id IN (0,1)
GROUP BY s.name, t.name
ORDER BY row_count DESC;

-- Date range check for the main date columns
SELECT MIN(order_purchase_timestamp) AS min_d, MAX(order_purchase_timestamp) AS max_d FROM stg.orders;
SELECT MIN(review_creation_date) AS min_d, MAX(review_creation_date) AS max_d FROM stg.order_reviews;
SELECT MIN(shipping_limit_date) AS min_d, MAX(shipping_limit_date) AS max_d FROM stg.order_items;


/* =====================================================================
   4. Schema Review
   ===================================================================== */

-- List all staging columns with data types, lengths, and nullability
SELECT
    TABLE_NAME,
    ORDINAL_POSITION,
    COLUMN_NAME,
    DATA_TYPE,
    CHARACTER_MAXIMUM_LENGTH,
    IS_NULLABLE
FROM INFORMATION_SCHEMA.COLUMNS
WHERE TABLE_SCHEMA = 'stg'
ORDER BY
    TABLE_NAME,
    ORDINAL_POSITION;

-- Quick preview of the customers table
SELECT * FROM stg.customers;


/* =====================================================================
   5. Data Quality Checks
   ===================================================================== */

-- 5.1 Duplicate ZIP codes in geolocation
SELECT
    geolocation_zip_code_prefix,
    COUNT(*) AS records_count
FROM stg.geolocation
GROUP BY geolocation_zip_code_prefix
HAVING COUNT(*) > 1
ORDER BY records_count DESC;

-- 5.2 Orders with multiple payments
SELECT
    order_id,
    COUNT(*) AS payment_count,
    COUNT(DISTINCT payment_type) AS payment_types
FROM stg.order_payments
GROUP BY order_id
HAVING COUNT(*) > 1
ORDER BY payment_count DESC;

-- 5.3 Orders with multiple reviews
SELECT
    order_id,
    COUNT(*) AS review_count
FROM stg.order_reviews
GROUP BY order_id
HAVING COUNT(*) > 1
ORDER BY review_count DESC;

-- 5.4 Duplicate product categories in the translation table
SELECT
    product_category_name,
    COUNT(*) AS category_count
FROM stg.product_category_name_translation
GROUP BY product_category_name
HAVING COUNT(*) > 1;

-- 5.5 Duplicate product IDs
SELECT
    product_id,
    COUNT(*) AS product_count
FROM stg.products
GROUP BY product_id
HAVING COUNT(*) > 1;


/* =====================================================================
   6. Final Checks
   ===================================================================== */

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


