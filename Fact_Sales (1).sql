/* =====================================================================
   1. Create FactSales
   ===================================================================== */

-- Fact table: surrogate key, dimension keys, measures, and delivery/review metrics
IF OBJECT_ID('gold.FactSales') IS NOT NULL DROP TABLE gold.FactSales;
CREATE TABLE gold.FactSales (
    SalesKey        BIGINT        IDENTITY(1,1) NOT NULL CONSTRAINT PK_FactSales PRIMARY KEY,
    CustomerKey     INT           NOT NULL,
    ProductKey      INT           NOT NULL,
    SellerKey       INT           NOT NULL,
    OrderDetailsKey INT           NOT NULL,
    DateKey         INT           NOT NULL,
    OrderItemID     INT           NOT NULL,
    ItemsInOrder    TINYINT       NOT NULL,
    Price           DECIMAL(10,2) NOT NULL,
    FreightValue    DECIMAL(10,2) NOT NULL,
    TotalSales      DECIMAL(10,2) NOT NULL,
    DeliveryDays    INT           NULL,
    DelayDays       INT           NULL,
    IsLate          BIT           NULL,
    ReviewScore     TINYINT       NULL,
    CONSTRAINT UQ_FactSales_Grain UNIQUE (OrderDetailsKey, OrderItemID)  -- Grain: one row per order item
);


/* =====================================================================
   2. Load FactSales
   ===================================================================== */

-- Load one row per order item
-- CTEs: items (clean order items), items_n (item count per order),
--       ord (order dates), rev (latest review per order)
;WITH items AS (
    SELECT LOWER(LTRIM(RTRIM(oi.order_id)))                          AS order_id,
           TRY_CAST(TRY_CAST(oi.order_item_id AS FLOAT) AS INT)      AS order_item_id,
           LOWER(LTRIM(RTRIM(oi.product_id)))                        AS product_id,
           LOWER(LTRIM(RTRIM(oi.seller_id)))                         AS seller_id,
           TRY_CAST(oi.price         AS DECIMAL(10,2))               AS price,
           TRY_CAST(oi.freight_value AS DECIMAL(10,2))               AS freight_value
    FROM stg.order_items oi
),
items_n AS (
    SELECT order_id, order_item_id, product_id, seller_id, price, freight_value,
           COUNT(*) OVER (PARTITION BY order_id) AS items_in_order  -- same value on every item of the order
    FROM items
),
ord AS (
    SELECT LOWER(LTRIM(RTRIM(o.order_id)))                           AS order_id,
           LOWER(LTRIM(RTRIM(o.customer_id)))                        AS customer_id,
           TRY_CONVERT(DATETIME2, o.order_purchase_timestamp)        AS purchase_ts,
           TRY_CONVERT(DATETIME2, o.order_delivered_customer_date)   AS delivered_ts,
           TRY_CONVERT(DATETIME2, o.order_estimated_delivery_date)   AS estimated_ts
    FROM stg.orders o
),
rev AS (
    SELECT LOWER(LTRIM(RTRIM(r.order_id)))                           AS order_id,
           TRY_CAST(TRY_CAST(r.review_score AS FLOAT) AS INT)        AS score,
           ROW_NUMBER() OVER (PARTITION BY LOWER(LTRIM(RTRIM(r.order_id)))
                              ORDER BY TRY_CONVERT(DATETIME2, r.review_answer_timestamp) DESC,
                                       TRY_CONVERT(DATETIME2, r.review_creation_date)    DESC,
                                       r.review_id ASC)              AS rn
    FROM stg.order_reviews r
)
INSERT INTO gold.FactSales (CustomerKey, ProductKey, SellerKey, OrderDetailsKey, DateKey, OrderItemID, ItemsInOrder,
                            Price, FreightValue, TotalSales, DeliveryDays, DelayDays, IsLate, ReviewScore)
SELECT dc.CustomerKey, dp.ProductKey, ds.SellerKey, dod.OrderDetailsKey,
       CONVERT(INT, CONVERT(CHAR(8), o.purchase_ts, 112)),  -- DateKey = purchase date (YYYYMMDD)
       i.order_item_id,
       i.items_in_order,
       i.price,
       i.freight_value,
       i.price + i.freight_value,  -- TotalSales = price + freight
       -- DeliveryDays: calendar days from purchase to delivery (NULL if not delivered)
       CASE WHEN o.delivered_ts >= o.purchase_ts
            THEN DATEDIFF(DAY, CAST(o.purchase_ts AS DATE), CAST(o.delivered_ts AS DATE)) END,
       -- DelayDays: delivered date minus estimated date (positive = late, negative = early;
       --            NULL if not delivered)
       DATEDIFF(DAY, CAST(o.estimated_ts AS DATE), CAST(o.delivered_ts AS DATE)),
       -- IsLate: 1 = late, 0 = on time, NULL = not delivered (unknown, not 'on time')
       CASE WHEN o.delivered_ts IS NOT NULL AND o.estimated_ts IS NOT NULL
            THEN CASE WHEN CAST(o.delivered_ts AS DATE) > CAST(o.estimated_ts AS DATE) THEN 1 ELSE 0 END END,
       CASE WHEN rv.score BETWEEN 1 AND 5 THEN rv.score END  -- ReviewScore: latest review of the order (valid range 1-5)
FROM items_n i
LEFT JOIN ord o                ON o.order_id  = i.order_id
LEFT JOIN rev rv               ON rv.order_id = i.order_id AND rv.rn = 1
LEFT JOIN gold.DimCustomer dc     ON dc.CustomerID = o.customer_id
LEFT JOIN gold.DimProduct dp      ON dp.ProductID  = i.product_id
LEFT JOIN gold.DimSeller ds       ON ds.SellerID   = i.seller_id
LEFT JOIN gold.DimOrderDetails dod ON dod.OrderID  = i.order_id
ORDER BY dod.OrderDetailsKey, i.order_item_id;  -- ordered for a deterministic SalesKey


/* =====================================================================
   3. Load Verification
   ===================================================================== */

-- Verify load: row counts and money totals reconcile with staging
-- (nothing lost, nothing duplicated)
SELECT (SELECT COUNT(*) FROM gold.FactSales)                                    AS fact_rows,
       (SELECT COUNT(*) FROM stg.order_items)                                   AS stg_rows,
       (SELECT SUM(Price) FROM gold.FactSales)                                  AS fact_price,
       (SELECT SUM(TRY_CAST(price AS DECIMAL(12,2))) FROM stg.order_items)      AS stg_price,
       (SELECT SUM(FreightValue) FROM gold.FactSales)                           AS fact_freight,
       (SELECT SUM(TotalSales) FROM gold.FactSales)                             AS fact_total,
       (SELECT COUNT(DISTINCT OrderDetailsKey) FROM gold.FactSales)             AS distinct_orders;


/* =====================================================================
   4. Foreign Keys and Indexes
   ===================================================================== */

-- Foreign keys to all dimension tables
ALTER TABLE gold.FactSales ADD CONSTRAINT FK_FactSales_DimCustomer     FOREIGN KEY (CustomerKey)     REFERENCES gold.DimCustomer (CustomerKey);
ALTER TABLE gold.FactSales ADD CONSTRAINT FK_FactSales_DimProduct      FOREIGN KEY (ProductKey)      REFERENCES gold.DimProduct (ProductKey);
ALTER TABLE gold.FactSales ADD CONSTRAINT FK_FactSales_DimSeller       FOREIGN KEY (SellerKey)       REFERENCES gold.DimSeller (SellerKey);
ALTER TABLE gold.FactSales ADD CONSTRAINT FK_FactSales_DimOrderDetails FOREIGN KEY (OrderDetailsKey) REFERENCES gold.DimOrderDetails (OrderDetailsKey);
ALTER TABLE gold.FactSales ADD CONSTRAINT FK_FactSales_DimDate         FOREIGN KEY (DateKey)         REFERENCES gold.DimDate (DateKey);

-- Indexes on the foreign key columns
CREATE NONCLUSTERED INDEX IX_FactSales_CustomerKey     ON gold.FactSales (CustomerKey);
CREATE NONCLUSTERED INDEX IX_FactSales_ProductKey      ON gold.FactSales (ProductKey);
CREATE NONCLUSTERED INDEX IX_FactSales_SellerKey       ON gold.FactSales (SellerKey);
CREATE NONCLUSTERED INDEX IX_FactSales_OrderDetailsKey ON gold.FactSales (OrderDetailsKey);
CREATE NONCLUSTERED INDEX IX_FactSales_DateKey         ON gold.FactSales (DateKey);

-- Verify foreign keys: expected 5 rows, with is_disabled = 0 and is_not_trusted = 0 on every row
SELECT name, is_disabled, is_not_trusted
FROM sys.foreign_keys
WHERE parent_object_id = OBJECT_ID('gold.FactSales')
ORDER BY name;


/* =====================================================================
   5. Validation Queries
   ===================================================================== */

-- Row count through all dimension joins
-- NOTE: This query is missing its FROM clause; the working version is Test 1 below
SELECT COUNT(*) AS rows_through_all_dimensions
JOIN gold.DimDate         d   ON d.DateKey         = f.DateKey
JOIN gold.DimCustomer     c   ON c.CustomerKey     = f.CustomerKey
JOIN gold.DimSeller       s   ON s.SellerKey       = f.SellerKey
JOIN gold.DimProduct      p   ON p.ProductKey      = f.ProductKey
JOIN gold.DimOrderDetails od  ON od.OrderDetailsKey = f.OrderDetailsKey;

-- Check ItemsInOrder: lists orders where the stored value does not match the actual item count
-- Expected: 0 rows
SELECT OrderDetailsKey, COUNT(*) AS actual_items, MIN(ItemsInOrder) AS min_value, MAX(ItemsInOrder) AS max_value
FROM gold.FactSales
GROUP BY OrderDetailsKey
HAVING COUNT(*) <> MIN(ItemsInOrder) OR MIN(ItemsInOrder) <> MAX(ItemsInOrder);

-- Distinct orders vs. weighted order count (SUM of 1 / ItemsInOrder); both should match
SELECT COUNT(DISTINCT OrderDetailsKey)      AS orders_distinct,
       ROUND(SUM(1.0e0 / ItemsInOrder), 2)  AS orders_weighted
FROM gold.FactSales;

-- Review score: item-level average (naive) vs. order-level average, plus items without a review
SELECT ROUND(AVG(CAST(ReviewScore AS FLOAT)), 4)                                    AS avg_item_level_naive,
       ROUND(SUM(ReviewScore * 1.0e0 / ItemsInOrder)
             / SUM(CASE WHEN ReviewScore IS NOT NULL THEN 1.0e0 / ItemsInOrder END), 4) AS avg_order_level,
       SUM(CASE WHEN ReviewScore IS NULL THEN 1 ELSE 0 END)                         AS items_without_review
FROM gold.FactSales;

-- Delivery metrics: late, on-time, and not-delivered items, plus average delivery days
SELECT SUM(CASE WHEN IsLate = 1 THEN 1 ELSE 0 END)           AS late_items,
       SUM(CASE WHEN IsLate = 0 THEN 1 ELSE 0 END)           AS on_time_items,
       SUM(CASE WHEN IsLate IS NULL THEN 1 ELSE 0 END)       AS not_delivered_items,
       SUM(CASE WHEN DeliveryDays IS NULL THEN 1 ELSE 0 END) AS deliverydays_null,
       ROUND(AVG(CAST(DeliveryDays AS FLOAT)), 2)            AS avg_delivery_days
FROM gold.FactSales;

-- Sales by year
SELECT d.YearNumber, COUNT(*) AS items, COUNT(DISTINCT f.OrderDetailsKey) AS orders, SUM(f.TotalSales) AS total_sales
FROM gold.FactSales f
JOIN gold.DimDate d ON d.DateKey = f.DateKey
GROUP BY d.YearNumber
ORDER BY d.YearNumber;

-- Top 5 product categories by sales
SELECT TOP (5) p.CategoryEnglish, COUNT(*) AS items, SUM(f.TotalSales) AS total_sales
FROM gold.FactSales f
JOIN gold.DimProduct p ON p.ProductKey = f.ProductKey
GROUP BY p.CategoryEnglish
ORDER BY total_sales DESC;

-- Sales by main payment type
SELECT od.PaymentType, SUM(f.TotalSales) AS total_sales
FROM gold.FactSales f
JOIN gold.DimOrderDetails od ON od.OrderDetailsKey = f.OrderDetailsKey
GROUP BY od.PaymentType
ORDER BY total_sales DESC;

-- Unique buying customers
SELECT COUNT(DISTINCT c.CustomerUniqueID) AS buying_customers
FROM gold.FactSales f
JOIN gold.DimCustomer c ON c.CustomerKey = f.CustomerKey;


/* =====================================================================
   6. Tests
   ===================================================================== */

-- NOTE: Tests 1-5 and 7 repeat queries from section 5 (same logic)

-- Test 1: star join through all 5 dimensions returns exactly the fact rows
-- (no loss, no duplication)
SELECT COUNT(*) AS rows_through_all_dimensions
FROM gold.FactSales f
JOIN gold.DimDate         d   ON d.DateKey         = f.DateKey
JOIN gold.DimCustomer     c   ON c.CustomerKey     = f.CustomerKey
JOIN gold.DimSeller       s   ON s.SellerKey       = f.SellerKey
JOIN gold.DimProduct      p   ON p.ProductKey      = f.ProductKey
JOIN gold.DimOrderDetails od  ON od.OrderDetailsKey = f.OrderDetailsKey;

-- Test 2: delivery metrics (late, on-time, not delivered, average delivery days)
SELECT SUM(CASE WHEN IsLate = 1 THEN 1 ELSE 0 END)           AS late_items,
       SUM(CASE WHEN IsLate = 0 THEN 1 ELSE 0 END)           AS on_time_items,
       SUM(CASE WHEN IsLate IS NULL THEN 1 ELSE 0 END)       AS not_delivered_items,
       SUM(CASE WHEN DeliveryDays IS NULL THEN 1 ELSE 0 END) AS deliverydays_null,
       ROUND(AVG(CAST(DeliveryDays AS FLOAT)), 2)            AS avg_delivery_days
FROM gold.FactSales;

-- Test 3: sales by year (DimDate)
SELECT d.YearNumber, COUNT(*) AS items, COUNT(DISTINCT f.OrderDetailsKey) AS orders, SUM(f.TotalSales) AS total_sales
FROM gold.FactSales f
JOIN gold.DimDate d ON d.DateKey = f.DateKey
GROUP BY d.YearNumber
ORDER BY d.YearNumber;

-- Test 4: top 5 product categories by sales (DimProduct)
SELECT TOP (5) p.CategoryEnglish, COUNT(*) AS items, SUM(f.TotalSales) AS total_sales
FROM gold.FactSales f
JOIN gold.DimProduct p ON p.ProductKey = f.ProductKey
GROUP BY p.CategoryEnglish
ORDER BY total_sales DESC;

-- Test 5: sales by the order's main payment type (DimOrderDetails)
SELECT od.PaymentType, SUM(f.TotalSales) AS total_sales
FROM gold.FactSales f
JOIN gold.DimOrderDetails od ON od.OrderDetailsKey = f.OrderDetailsKey
GROUP BY od.PaymentType
ORDER BY total_sales DESC;

-- Test 6: top 3 customer states by sales (DimCustomer)
SELECT TOP (3) c.State, SUM(f.TotalSales) AS total_sales
FROM gold.FactSales f
JOIN gold.DimCustomer c ON c.CustomerKey = f.CustomerKey
GROUP BY c.State
ORDER BY total_sales DESC;

-- Test 7: unique buying customers (CustomerKey is per order, so count CustomerUniqueID instead)
SELECT COUNT(DISTINCT c.CustomerUniqueID) AS buying_customers
FROM gold.FactSales f
JOIN gold.DimCustomer c ON c.CustomerKey = f.CustomerKey;
