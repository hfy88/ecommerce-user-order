-- ============================================================
-- 电商用户分层与商品结构分析（v2 修正版 2026-11-18）
-- 库：order_user_clean
-- 成交口径：is_closed = 1（等价 order_status IN ('Delivered','Shipped','Paid')）
-- 执行要求：MySQL 8.0+（使用窗口函数）；整段一次性执行，不要拆成单句
-- 修正要点：锚点改为「表」而不是「用户变量」，避免 @anchor 丢失导致 R_days 全空
-- ============================================================


-- ============================================================
-- 0. 锚点表：把「最晚成交时间」持久化，任何会话都能取到
--    执行完先看一眼，锚点必须是 2025-01-02 18:30:00、成交单 68,116
-- ============================================================

DROP TABLE IF EXISTS order_user_clean.rpt_anchor;
CREATE TABLE order_user_clean.rpt_anchor AS
SELECT MAX(order_time) AS anchor_time,
       COUNT(*)        AS closed_orders
FROM order_user_clean.orders_clean
WHERE is_closed = 1;

SELECT anchor_time AS 锚点日期, closed_orders AS 成交单数 FROM order_user_clean.rpt_anchor;
-- 期望：2025-01-02 18:30:00 | 68116。若锚点为 NULL，后面 R_days 会全部为空，必须先查原因

-- ============================================================
-- ① 按用户聚合 R / F / M（成交口径）
--    R_days 用标量子查询取锚点，不依赖 @变量
-- ============================================================
DROP TABLE IF EXISTS order_user_clean.rpt_rfm_base;
CREATE TABLE order_user_clean.rpt_rfm_base AS
SELECT user_id,
       DATEDIFF((SELECT anchor_time FROM order_user_clean.rpt_anchor),
                MAX(order_time))            AS R_days,
       COUNT(DISTINCT order_id)             AS F,
       ROUND(SUM(COALESCE(amount, 0)), 2)   AS M,
       MAX(order_time)                      AS last_order_time,
       MIN(order_time)                       AS first_order_time
FROM order_user_clean.orders_clean
WHERE is_closed = 1
GROUP BY user_id;


-- ============================================================
-- ② RFM 打分（平均秩百分位，替代 NTILE）+ 八分群
--    pct = (RANK + (同值人数-1)/2) / 总人数
--    分档 = LEAST(4, GREATEST(1, CEIL(4 * pct)))
--    ROUND(...,9) 防浮点把 0.25 算成 0.2500000001 多跳一档
-- ============================================================
DROP TABLE IF EXISTS order_user_clean.rpt_rfm_v2;
CREATE TABLE order_user_clean.rpt_rfm_v2 AS
WITH
-- 表一：原始 R/F/M + 三个百分位（平均秩，同值取中点）
t1 AS (
    SELECT t.*,
           (RANK() OVER (ORDER BY t.R_days DESC)
            + (COUNT(*) OVER (PARTITION BY t.R_days) - 1) / 2.0) / COUNT(*) OVER () AS pct_r,
           (RANK() OVER (ORDER BY t.F)
            + (COUNT(*) OVER (PARTITION BY t.F) - 1) / 2.0) / COUNT(*) OVER () AS pct_f,
           (RANK() OVER (ORDER BY t.M)
            + (COUNT(*) OVER (PARTITION BY t.M) - 1) / 2.0) / COUNT(*) OVER () AS pct_m
    FROM order_user_clean.rpt_rfm_base t
),
-- 表二：百分位 → 1~4 分
t2 AS (
    SELECT user_id, R_days, F, M, last_order_time, first_order_time,
           LEAST(4, GREATEST(1, CEIL(ROUND(4 * pct_r, 9)))) AS R_score,
           LEAST(4, GREATEST(1, CEIL(ROUND(4 * pct_f, 9)))) AS F_score,
           LEAST(4, GREATEST(1, CEIL(ROUND(4 * pct_m, 9)))) AS M_score
    FROM t1
),
-- 表三：加权总分 + 八分群 + 单次购买标记
t3 AS (
    SELECT t2.*,
           ROUND(0.25 * R_score + 0.35 * F_score + 0.40 * M_score, 3) AS RFM_score,
           CASE WHEN R_score >= 3 AND F_score >= 3 AND M_score >= 3 THEN '重要价值用户'
                WHEN R_score <= 2 AND F_score >= 3 AND M_score >= 3 THEN '重要保持用户'
                WHEN R_score >= 3 AND F_score <= 2 AND M_score >= 3 THEN '重要发展用户'
                WHEN R_score <= 2 AND F_score <= 2 AND M_score >= 3 THEN '重要挽留用户'
                WHEN R_score >= 3 AND F_score >= 3 AND M_score <= 2 THEN '一般价值用户'
                WHEN R_score <= 2 AND F_score >= 3 AND M_score <= 2 THEN '一般保持用户'
                WHEN R_score >= 3 AND F_score <= 2 AND M_score <= 2 THEN '一般发展用户'
                ELSE '流失风险用户' END AS segment,
           IF(F = 1, 1, 0) AS is_single_purchase
    FROM t2
)
SELECT * FROM t3;

CREATE INDEX idx_rfm_v2_user ON order_user_clean.rpt_rfm_v2(user_id);


-- ============================================================
-- ③ 优先级 + 运营动作（分群 → 优先级 → 具体动作）
-- ============================================================
ALTER TABLE order_user_clean.rpt_rfm_v2 ADD COLUMN priority VARCHAR(24);
ALTER TABLE order_user_clean.rpt_rfm_v2 ADD COLUMN action_note VARCHAR(64);

UPDATE order_user_clean.rpt_rfm_v2 SET priority = CASE segment
    WHEN '重要价值用户' THEN 'P0-重点维护'
    WHEN '重要保持用户' THEN 'P1-高价值唤回'
    WHEN '重要发展用户' THEN 'P1-重点发展'
    WHEN '重要挽留用户' THEN 'P1-挽留唤回'
    WHEN '流失风险用户' THEN 'P2-流失唤醒'
    ELSE 'P3-一般运营' END;

UPDATE order_user_clean.rpt_rfm_v2 SET action_note = CASE segment
    WHEN '重要价值用户' THEN '会员权益+新品优先，守住复购'
    WHEN '重要保持用户' THEN '高价值久未购，专属召回券+1v1触达'
    WHEN '重要发展用户' THEN '近期买过但频次低，凑单套装提连带'
    WHEN '重要挽留用户' THEN '高额但久未购，大额召回券+电话回访'
    WHEN '一般价值用户' THEN '轻量触达，控制补贴成本'
    WHEN '一般保持用户' THEN '低频唤回，内容活动触达'
    WHEN '一般发展用户' THEN '引导二次购买，发复购券'
    ELSE '低成本批量唤醒，不投重资源' END;

-- ============================================================
-- ⑤ 未购用户成层（把 51,887 个没下过单的注册用户补回来）
--    若 user_clean 有 register_time，可在此加 u.register_time
-- ============================================================
DROP TABLE IF EXISTS order_user_clean.rpt_user_all_v2;
CREATE TABLE order_user_clean.rpt_user_all_v2 AS
SELECT u.user_id,
       IF(r.user_id IS NULL, 0, 1)   AS has_order,
       r.R_days, r.F, r.M,
       r.R_score, r.F_score, r.M_score, r.RFM_score,
       IFNULL(r.segment, '未购用户')                          AS segment,
       IFNULL(r.priority, 'P2-首单转化')                      AS priority,
       IFNULL(r.action_note, '首单券+新客专区，降低首单门槛')  AS action_note
FROM order_user_clean.user_clean u
LEFT JOIN order_user_clean.rpt_rfm_v2 r ON u.user_id = r.user_id;


-- ============================================================
-- ⑥ 商品 GMV 聚合
-- ============================================================
DROP TABLE IF EXISTS order_user_clean.rpt_product_gmv;
CREATE TABLE order_user_clean.rpt_product_gmv AS
SELECT product_id,
       MAX(product_name) AS product_name,
       MAX(brand)        AS brand,
       MAX(category)     AS category,
       COUNT(*)          AS orders,
       SUM(quantity)     AS units,
       SUM(COALESCE(amount, 0)) AS gmv
FROM order_user_clean.orders_clean
WHERE is_closed = 1
GROUP BY product_id;


-- ============================================================
-- ⑦ 商品 ABC 分层（「加入前累计占比」判档，防首行跳档；二级排序保证确定）
-- ============================================================
DROP TABLE IF EXISTS order_user_clean.rpt_product_abc;
CREATE TABLE order_user_clean.rpt_product_abc AS
SELECT g.product_id, g.product_name, g.brand, g.category, g.orders, g.units, g.gmv,
       SUM(g.gmv) OVER (ORDER BY g.gmv DESC, g.product_id
            ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) / SUM(g.gmv) OVER () AS cum_share,
       CASE WHEN (SUM(g.gmv) OVER (ORDER BY g.gmv DESC, g.product_id
                    ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) - g.gmv)
                    / SUM(g.gmv) OVER () < 0.70 THEN 'A'
            WHEN (SUM(g.gmv) OVER (ORDER BY g.gmv DESC, g.product_id
                    ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) - g.gmv)
                    / SUM(g.gmv) OVER () < 0.90 THEN 'B'
            ELSE 'C' END AS abc_class
FROM order_user_clean.rpt_product_gmv g;


-- ============================================================
-- ⑧ 商品四象限（GMV 高低 × 销量高低）
-- ============================================================
DROP TABLE IF EXISTS order_user_clean.rpt_product_seg;
CREATE TABLE order_user_clean.rpt_product_seg AS
SELECT p.*,
       CASE WHEN p.gmv_half = 2 AND p.unit_half = 2 THEN '明星款'
            WHEN p.gmv_half = 2 AND p.unit_half = 1 THEN '利润款'
            WHEN p.gmv_half = 1 AND p.unit_half = 2 THEN '引流款'
            ELSE '长尾款' END AS quadrant
FROM (
    SELECT a.*,
           NTILE(2) OVER (ORDER BY gmv)   AS gmv_half,
           NTILE(2) OVER (ORDER BY units) AS unit_half
    FROM order_user_clean.rpt_product_abc a
) p;


-- ============================================================
-- ⑨ 未购/首单转化名单（注册但从未成交）
-- ============================================================
SELECT user_id, register_time, register_channel, click_count, cart_count
FROM order_user_clean.user_clean u
WHERE NOT EXISTS (
    SELECT 1 FROM order_user_clean.orders_clean o
    WHERE o.user_id = u.user_id AND o.is_closed = 1
);


-- ============================================================
-- ⑩ 区域渗透率（先在高渗透省推渠道：低垂果实）
-- ============================================================
SELECT u.user_province_name AS 省份,
       MAX(u.user_province_gdp)        AS 省份GDP,
       MAX(u.user_province_population) AS 人口,
       COUNT(DISTINCT u.user_id)       AS 用户数,
       COUNT(DISTINCT CASE WHEN o.is_closed = 1 THEN o.user_id END) AS 购买用户,
       ROUND(COUNT(DISTINCT CASE WHEN o.is_closed = 1 THEN o.user_id END)
             / NULLIF(COUNT(DISTINCT u.user_id), 0), 4) AS 渗透率,
       ROUND(SUM(CASE WHEN o.is_closed = 1 THEN COALESCE(o.amount, 0) ELSE 0 END)
             / NULLIF(COUNT(DISTINCT u.user_id), 0), 2) AS 人均GMV,
       ROUND(SUM(CASE WHEN o.is_closed = 1 THEN COALESCE(o.amount, 0) ELSE 0 END)
             / NULLIF(COUNT(DISTINCT CASE WHEN o.is_closed = 1 THEN o.user_id END), 0), 2) AS 购买用户人均GMV
FROM order_user_clean.user_clean u
LEFT JOIN order_user_clean.orders_clean o ON u.user_id = o.user_id
GROUP BY u.user_province_name
HAVING COUNT(DISTINCT u.user_id) >= 30
ORDER BY 渗透率 DESC;


-- ============================================================
-- ⑪ 流失预警（最该挽留的排最前：重要保持 > 高额 > 久未购）
-- ============================================================
SELECT user_id, R_days, F, M, segment, priority, action_note
FROM order_user_clean.rpt_rfm_v2
WHERE segment IN ('流失风险用户', '重要保持用户', '重要挽留用户') OR R_days >= 60
ORDER BY (segment = '重要保持用户') DESC, M DESC, R_days DESC;


-- ============================================================
-- ⑫ 校验（全部应 PASS）
-- ============================================================

-- V0 锚点与 R_days 非空：这两句是 2026-11-18 事故的直接防线，期望都是 0
SELECT COUNT(*) AS 锚点为空 FROM order_user_clean.rpt_anchor WHERE anchor_time IS NULL;
SELECT COUNT(*) AS R_days为空 FROM order_user_clean.rpt_rfm_base WHERE R_days IS NULL;

-- V1 同值同分：期望 0 行（有行说明并列被拆开）
SELECT 'R' AS 维度, COUNT(*) AS 被拆取值数 FROM (
    SELECT R_days FROM order_user_clean.rpt_rfm_v2 GROUP BY R_days HAVING COUNT(DISTINCT R_score) > 1) a
UNION ALL SELECT 'F', COUNT(*) FROM (
    SELECT F FROM order_user_clean.rpt_rfm_v2 GROUP BY F HAVING COUNT(DISTINCT F_score) > 1) b
UNION ALL SELECT 'M', COUNT(*) FROM (
    SELECT M FROM order_user_clean.rpt_rfm_v2 GROUP BY M HAVING COUNT(DISTINCT M_score) > 1) c;

-- V2 F=1 不越级：期望 0
SELECT COUNT(*) AS f1_越级人数
FROM order_user_clean.rpt_rfm_v2 WHERE F = 1 AND F_score >= 3;

-- V3 分群完备：期望合计 46,786，且 8 个分群都有数
SELECT segment AS 分群, COUNT(*) AS 人数
FROM order_user_clean.rpt_rfm_v2 GROUP BY segment
UNION ALL SELECT '合计', COUNT(*) FROM order_user_clean.rpt_rfm_v2;

-- V4 金额对账：两列应完全相等（¥117,152,475.77）
SELECT (SELECT ROUND(SUM(M), 2) FROM order_user_clean.rpt_rfm_v2) AS RFM合计,
       (SELECT ROUND(SUM(amount), 2) FROM order_user_clean.orders_clean WHERE is_closed = 1) AS 订单合计;

-- V5 用户覆盖：98,673 = 46,786 + 51,887
SELECT (SELECT COUNT(*) FROM order_user_clean.user_clean) AS 注册用户,
       (SELECT COUNT(*) FROM order_user_clean.rpt_user_all_v2 WHERE has_order = 1) AS 成交用户,
       (SELECT COUNT(*) FROM order_user_clean.rpt_user_all_v2 WHERE has_order = 0) AS 未购用户,
       (SELECT COUNT(*) FROM order_user_clean.rpt_user_all_v2) AS 分层合计;

-- V6 单次购买的用户落在哪些群：期望只有「重要挽留 / 流失风险」有数，高价值群全为 0
SELECT segment AS 分群, COUNT(*) AS 只买1次人数
FROM order_user_clean.rpt_rfm_v2
WHERE F = 1
GROUP BY segment
ORDER BY 只买1次人数 DESC;


-- ============================================================
-- ⑬ 「不做」的可行性检测（面试可当场跑）
-- ============================================================
-- 购物篮：同订单多商品（期望无结果 → 单商品订单，不做捆绑/关联规则）
SELECT order_id, COUNT(DISTINCT product_id) AS n
FROM order_user_clean.orders_clean
GROUP BY order_id HAVING n > 1 LIMIT 10;

-- 履约时效：1970 占位值（期望等于成交单数 → 无真实履约时长，不做时效分析）
SELECT COUNT(*) AS 占位数
FROM order_user_clean.orders_clean
WHERE YEAR(fulfillment_time) = 1970;
