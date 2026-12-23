-- ============================================================
-- 电商行为日志数据质量检查（DuckDB SQL，可复用）
-- 输入：原始事件表 raw，字段
--   event_time, event_type, product_id, category_id, category_code,
--   brand, price, user_id, user_session
-- 用法：先把月度 CSV 读入 raw，再逐段运行。每段输出一张检查表，
--      结果对照 README“埋点校验”一节解读。
-- ============================================================

-- 0. 统一时间字段
CREATE OR REPLACE TABLE raw_t AS
SELECT *, CAST(event_time AS TIMESTAMP) AS ts FROM raw;

-- 1. 总览：行数、时间范围、主键数量
SELECT COUNT(*)                     AS rows,
       MIN(ts)                      AS first_event,
       MAX(ts)                      AS last_event,
       COUNT(DISTINCT user_id)      AS users,
       COUNT(DISTINCT user_session) AS sessions,
       COUNT(DISTINCT product_id)   AS products
FROM raw_t;

-- 2. 完整性：各字段空值率
SELECT AVG(CASE WHEN user_session  IS NULL THEN 1.0 ELSE 0 END) AS session_null_rate,
       AVG(CASE WHEN brand         IS NULL THEN 1.0 ELSE 0 END) AS brand_null_rate,
       AVG(CASE WHEN category_code IS NULL THEN 1.0 ELSE 0 END) AS category_code_null_rate,
       AVG(CASE WHEN price         IS NULL THEN 1.0 ELSE 0 END) AS price_null_rate
FROM raw_t;

-- 3. 有效性：价格异常（≤0 或高于 P99.9 的 10 倍）
WITH p AS (SELECT quantile_cont(price, 0.999) AS p999 FROM raw_t WHERE price > 0)
SELECT event_type,
       SUM(CASE WHEN price <= 0 THEN 1 ELSE 0 END)           AS price_le_0,
       SUM(CASE WHEN price > 10 * p.p999 THEN 1 ELSE 0 END)  AS price_extreme
FROM raw_t, p
GROUP BY event_type
ORDER BY event_type;

-- 4. 唯一性：按月、按事件的完全重复率
--    某一事件的重复率长期显著高于其他事件，通常是该事件的上报逻辑有问题
WITH r AS (SELECT date_trunc('month', ts) AS m, event_type, COUNT(*) AS n_rows
           FROM raw_t GROUP BY 1, 2),
     d AS (SELECT date_trunc('month', ts) AS m, event_type, COUNT(*) AS n_distinct
           FROM (SELECT DISTINCT * FROM raw_t) GROUP BY 1, 2)
SELECT r.m AS month, r.event_type, n_rows,
       n_rows - n_distinct                            AS duplicates,
       ROUND((n_rows - n_distinct) * 100.0 / n_rows, 2) AS dup_pct
FROM r JOIN d USING (m, event_type)
ORDER BY month, event_type;

-- 以下检查基于去重、剔除无效价格后的事件表
CREATE OR REPLACE TABLE ev AS
SELECT DISTINCT ts, CAST(ts AS DATE) AS d, date_trunc('month', ts) AS m,
       event_type, product_id, brand, price, user_id, user_session
FROM raw_t
WHERE price > 0 AND user_session IS NOT NULL;

-- 5. 一致性：事件顺序是否合理
--    购买会话中没有浏览、移出购物车之前没有加购，比例过高说明漏报或观测起点截断
WITH s AS (
    SELECT m, user_session,
           MAX(CASE WHEN event_type = 'view'     THEN 1 ELSE 0 END) AS v,
           MAX(CASE WHEN event_type = 'purchase' THEN 1 ELSE 0 END) AS p
    FROM ev GROUP BY 1, 2),
rm AS (
    SELECT r.m,
           EXISTS (SELECT 1 FROM ev c
                   WHERE c.event_type = 'cart' AND c.user_id = r.user_id
                     AND c.product_id = r.product_id AND c.ts <= r.ts) AS had_cart
    FROM ev r WHERE r.event_type = 'remove_from_cart')
SELECT s.m AS month,
       ROUND(SUM(CASE WHEN p = 1 AND v = 0 THEN 1 ELSE 0 END) * 100.0
             / NULLIF(SUM(p), 0), 2)                                  AS purchase_without_view_pct,
       ROUND((SELECT AVG(CASE WHEN had_cart THEN 0.0 ELSE 100.0 END)
              FROM rm WHERE rm.m = s.m), 2)                           AS remove_without_cart_pct
FROM s GROUP BY s.m ORDER BY s.m;

-- 6. 及时性与稳定性：日事件量相对前 7 日均值波动超过 ±30% 的日期
WITH daily AS (
    SELECT d, event_type, COUNT(*) AS n FROM ev GROUP BY 1, 2),
w AS (
    SELECT d, event_type, n,
           AVG(n) OVER (PARTITION BY event_type ORDER BY d
                        ROWS BETWEEN 7 PRECEDING AND 1 PRECEDING) AS prev7_avg
    FROM daily)
SELECT d, event_type, n, ROUND(prev7_avg) AS prev7_avg,
       ROUND((n - prev7_avg) * 100.0 / prev7_avg, 1) AS change_pct
FROM w
WHERE prev7_avg IS NOT NULL AND ABS(n - prev7_avg) > 0.3 * prev7_avg
ORDER BY d, event_type;

-- 7. 口径断点：加购/浏览比在哪一天前后变化最大（前 7 天均值 vs 后 7 天均值）
--    用户行为不会一夜之间改变，阶梯式变化应先核对埋点或版本变更记录
WITH r AS (
    SELECT d,
           SUM(CASE WHEN event_type = 'cart' THEN 1 ELSE 0 END) * 1.0
           / NULLIF(SUM(CASE WHEN event_type = 'view' THEN 1 ELSE 0 END), 0) AS cart_per_view
    FROM ev GROUP BY d),
w AS (
    SELECT d, cart_per_view,
           AVG(cart_per_view) OVER (ORDER BY d ROWS BETWEEN 7 PRECEDING AND 1 PRECEDING) AS before7,
           AVG(cart_per_view) OVER (ORDER BY d ROWS BETWEEN CURRENT ROW AND 6 FOLLOWING)  AS after7,
           COUNT(*)           OVER (ORDER BY d ROWS BETWEEN 7 PRECEDING AND 1 PRECEDING) AS n_before,
           COUNT(*)           OVER (ORDER BY d ROWS BETWEEN CURRENT ROW AND 6 FOLLOWING)  AS n_after
    FROM r)
SELECT d AS break_date, ROUND(before7, 3) AS before7_avg, ROUND(after7, 3) AS after7_avg,
       ROUND(ABS(after7 - before7), 3) AS shift
FROM w
WHERE n_before = 7 AND n_after = 7
ORDER BY shift DESC
LIMIT 3;
