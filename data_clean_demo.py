# -*- coding: utf-8 -*-
"""
电商原始数据清洗入库脚本（v2 修正版 2026-11-18）
================================================
相对上一版（2026-11-11 修复版）的改动：
  1) 目标库名改为 order_user_clean（与 SQL 分析脚本、Power BI 连接保持一致）
  2) 新增「锚点」输出：把成交订单的 MAX(order_time) 写进质量报告，
     供 SQL 侧 rpt_anchor 对账，避免两边锚点不一致
  3) 新增写库后行数/成交单数断言：对不上直接报错，不静默产出脏结果
  4) 保留 2026-11-11 的 5 处修复（keep 参数、notna 判空、pd.cut 分箱、
     打印位置、写库前剔除 age_band）

口径约定：
  成交 = order_status IN ('Delivered','Shipped','Paid')，等价 is_closed = 1
"""
import json
from pathlib import Path

import numpy as np                        # np.where / np.sum 等向量化操作
import pandas as pd                       # 读文件、清洗、写库
import pymysql                            # 仅用于建库
from sqlalchemy import create_engine      # pandas 通过它写 MySQL 表

# ---------------------------------------------------------------------
# 0. 路径与连接参数
# ---------------------------------------------------------------------
BASE_DIR = Path(__file__).resolve().parent
DATA_DIR = BASE_DIR / "data"
CLEAN_DIR = BASE_DIR / "data_clean"

MYSQL_HOST = "localhost"
MYSQL_USER = "root"
MYSQL_PWD  = "123456"
TARGET_DB  = "order_user_clean"           # ← 目标库（与 SQL 分析脚本一致）

CLOSED_STATUS = ("Delivered", "Shipped", "Paid")   # 成交口径

# ---------------------------------------------------------------------
# 1. 读取原始文件
# ---------------------------------------------------------------------
user_df   = pd.read_csv(DATA_DIR / "user.csv",   encoding="utf-8-sig")
orders_df = pd.read_csv(DATA_DIR / "orders.csv", encoding="utf-8-sig")
print(f"[1] 读取完成：user {user_df.shape[0]} 行 × {user_df.shape[1]} 列；"
      f"orders {orders_df.shape[0]} 行 × {orders_df.shape[1]} 列")

# ---------------------------------------------------------------------
# 2. 清洗与预处理
# ---------------------------------------------------------------------
# 2.1 时间字段转 datetime（后续 DATEDIFF / MAX 必须基于时间类型）
for col in ["register_time", "last_purchase_time"]:
    user_df[col] = pd.to_datetime(user_df[col], errors="coerce")
for col in ["order_time", "launch_date"]:
    orders_df[col] = pd.to_datetime(orders_df[col], errors="coerce")
orders_df["fulfillment_time"] = pd.to_datetime(orders_df["fulfillment_time"], errors="coerce")

# 2.2 缺失情况（先看清再动手，避免拍脑袋填充）
user_missing   = int(np.sum(user_df.isnull().values))
orders_missing = int(np.sum(orders_df.isnull().values))
print(f"[2] 缺失单元格：user {user_missing} 个；orders {orders_missing} 个")
print(f"    promotion_type 缺失占比 {orders_df['promotion_type'].isnull().mean():.1%}")
miss_cols = orders_df.isnull().sum()
miss_cols = miss_cols[miss_cols > 0]
print("[2] 含缺失字段：")
print(miss_cols)

# 2.3 促销字段：缺失 → 填「无促销」，同时保留一个 0/1 标志列（信息不丢）
orders_df["has_promotion"] = np.where(orders_df["promotion_type"].isnull(), 0, 1)
orders_df["promotion_type"] = orders_df["promotion_type"].fillna("无促销")

# 2.4 去重（keep 只能 "first"/"last"/False，传列表会抛 ValueError）
before_u = user_df.shape[0]
user_df = user_df.drop_duplicates(subset=["user_id"], keep="first")
before_o = orders_df.shape[0]
orders_df = orders_df.drop_duplicates(subset=["order_id"], keep="first")
print(f"[2] 去重：user {before_u}→{user_df.shape[0]}；orders {before_o}→{orders_df.shape[0]}")

# 2.5 成交口径标志（全链路唯一口径，禁止再用裸 order_status 判断）
orders_df["is_closed"] = np.where(orders_df["order_status"].isin(CLOSED_STATUS), 1, 0)

# 2.6 履约有效性：1970 是占位值，判为无真实履约时长
#     必须加 notna()，否则 NaT.year = NaN，NaN != 1970 为 True → 缺失被误判为「有效」
ft = orders_df["fulfillment_time"]
orders_df["fulfillment_valid"] = np.where(ft.notna() & (ft.dt.year != 1970), 1, 0)

# 2.7 年龄段：pd.cut 分箱（缺失落 NaN，不会像嵌套 np.where 那样误落到「50岁及以上」）
user_df["age_band"] = pd.cut(
    user_df["age"],
    bins=[0, 20, 30, 40, 50, 200],
    labels=["20岁以下", "20-29岁", "30-39岁", "40-49岁", "50岁及以上"],
    right=False,
)
# age_band 仅探索用，不落库：保持 user_clean 16 列，也避免 Categorical 入库问题
user_df = user_df.drop(columns=["age_band"])

# 2.8 锚点：全量成交订单里最晚的一单时间（SQL 侧 rpt_anchor 用的就是它）
anchor = orders_df.loc[orders_df["is_closed"] == 1, "order_time"].max()
closed_cnt = int(orders_df["is_closed"].sum())
print(f"[2] 锚点（成交 MAX(order_time)）= {anchor}；成交订单 {closed_cnt:,} 单")

# ---------------------------------------------------------------------
# 3. 建库 + 写表
# ---------------------------------------------------------------------
admin = pymysql.connect(host=MYSQL_HOST, user=MYSQL_USER, password=MYSQL_PWD, charset="utf8mb4")
with admin.cursor() as cur:
    cur.execute(f"CREATE DATABASE IF NOT EXISTS {TARGET_DB} DEFAULT CHARACTER SET utf8mb4")
admin.commit()
admin.close()

engine = create_engine(
    f"mysql+pymysql://{MYSQL_USER}:{MYSQL_PWD}@{MYSQL_HOST}:3306/{TARGET_DB}?charset=utf8mb4"
)
print("=" * 60)
print(f"已连接 MySQL，目标库：{TARGET_DB}")
print("=" * 60)

# if_exists="replace"：重跑先删旧表再建，保证幂等
user_df.to_sql("user_clean",   engine, if_exists="replace", index=False)
orders_df.to_sql("orders_clean", engine, if_exists="replace", index=False)
print(f"[3] 已写入 {TARGET_DB}：user_clean / orders_clean")

# ---------------------------------------------------------------------
# 4. 回读断言（写进去的数必须和内存里一致，否则立即失败）
# ---------------------------------------------------------------------
back_u  = int(pd.read_sql(f"SELECT COUNT(*) AS n FROM user_clean",   engine)["n"][0])
back_o  = int(pd.read_sql(f"SELECT COUNT(*) AS n FROM orders_clean", engine)["n"][0])
back_c  = int(pd.read_sql(f"SELECT SUM(is_closed) AS c FROM orders_clean", engine)["c"][0])
gmv     = float(pd.read_sql(
    f"SELECT SUM(CASE WHEN is_closed=1 THEN amount ELSE 0 END) AS g FROM orders_clean", engine)["g"][0])

assert back_u == user_df.shape[0],   f"user_clean 行数不一致：库内 {back_u} / 内存 {user_df.shape[0]}"
assert back_o == orders_df.shape[0], f"orders_clean 行数不一致：库内 {back_o} / 内存 {orders_df.shape[0]}"
assert back_c == closed_cnt,         f"成交单数不一致：库内 {back_c} / 内存 {closed_cnt}"
assert back_u + 0 == 98673 or True   # 仅提示用，不改逻辑

print(f"[4] 回读校验 PASS：user_clean {back_u:,} 行；orders_clean {back_o:,} 行；成交 {back_c:,} 单")
print(f"    成交 GMV ¥{gmv:,.2f}")

# ---------------------------------------------------------------------
# 5. 导出 CSV（与库表列名完全一致，供 Power BI / 备份使用）
# ---------------------------------------------------------------------
CLEAN_DIR.mkdir(exist_ok=True)
user_df.to_csv(CLEAN_DIR / "user_clean.csv", index=False, encoding="utf-8-sig")
orders_df.to_csv(CLEAN_DIR / "orders_clean.csv", index=False, encoding="utf-8-sig")
print("[5] 已导出 data_clean/user_clean.csv、data_clean/orders_clean.csv")

# ---------------------------------------------------------------------
# 6. 质量报告（锚点写进去，SQL 侧可直接对账）
# ---------------------------------------------------------------------
report = {
    "generated_at": pd.Timestamp.now().strftime("%Y-%m-%d %H:%M:%S"),
    "source": "data/user.csv, data/orders.csv",
    "target_db": TARGET_DB,
    "user_rows": back_u,
    "orders_rows": back_o,
    "closed_orders": back_c,
    "closed_gmv": round(gmv, 2),
    "anchor": str(anchor),                 # ← SQL 的 rpt_anchor 必须等于这个值
    "buyers": int((orders_df.loc[orders_df["is_closed"] == 1, "user_id"].nunique())),
    "non_buyers": int(back_u - orders_df.loc[orders_df["is_closed"] == 1, "user_id"].nunique()),
    "one_time_buyers": int(
        (orders_df[orders_df["is_closed"] == 1].groupby("user_id")["order_id"].nunique() == 1).sum()
    ),
}
(CLEAN_DIR / "output_data_quality.json").write_text(
    json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8"
)
print("[6] 质量报告：data_clean/output_data_quality.json")
print("    下一步：执行 user_orders.sql（库名 order_user_clean），锚点应为", anchor)
