# IronCalc 公式对照

`arithmetic.xlsx` 来自 IronCalc 提交 `f93662006b8fb1c401dc870bbda26c5d60ac6037` 的 `xlsx/tests/calc_tests/arithmetic.xlsx`，按上游提供的 MIT 许可证使用，文件字节与上游一致。[上游文件](https://github.com/ironcalc/IronCalc/blob/f93662006b8fb1c401dc870bbda26c5d60ac6037/xlsx/tests/calc_tests/arithmetic.xlsx)

用第一张表 C2、D2 和 E2 的缓存值作对照。跨表公式和编辑在自检新建的表中进行，写出的工作簿放在临时目录。

## 表格引用（2026-12-24 加）

来自提交 `119aada6d72f81a0412032816835578c17e5cd83`，同样按 MIT 许可证使用，文件字节与上游一致。都由 Mac 版 Excel 16 保存，缓存值是 Excel 算的。

| 文件 | 上游路径 | 用来对照 |
|---|---|---|
| `tables.xlsx` | `xlsx/tests/calc_test_no_export/tables.xlsx` | 9 个表格，189 条表格引用：各个部分、列范围、`#This Row`、列名里的特殊字符、小计和筛选 |
| `tables_issue_1735.xlsx` | `xlsx/tests/calc_tests/tables_issue_1735.xlsx` | 几个部分合用（表头加数据、数据加合计），表格没有合计行的时候 |

## 数组公式（2026-12-24 加）

同一个提交、同样的许可证，文件字节与上游一致，都由 Mac 版 Excel 16 保存。起始格和铺到的每一格都比。

| 文件 | 上游路径 | 用来对照 |
|---|---|---|
| `arrays/SORT.xlsx` | `xlsx/tests/calc_tests/LOOKUP_AND_REFERENCE/SORT.xlsx` | SORT、SORTBY、UNIQUE、FILTER，混着数字、文字、错误和空格子怎么排 |
| `arrays/FILTER_ERRORS.xlsx` | `xlsx/tests/calc_tests/LOOKUP_AND_REFERENCE/FILTER_ERRORS.xlsx` | FILTER 一条都没有、条件大小不对、几个条件相乘相加 |
| `arrays/spill_operator.xlsx` | `xlsx/tests/calc_tests/spill_operator.xlsx` | `B2#`，对着不是起始格的地方用 |
| `arrays/overview.xlsx` | `xlsx/tests/DynamicArrays.xlsx` | SEQUENCE、TAKE，一个数组接着另一个，老式数组公式 |
| `arrays/legacy_and_dynamic.xlsx` | `xlsx/tests/dynamic_arrays.xlsx` | 老式数组公式和动态数组铺同样的数据，大小各不相同 |

查函数时，可以把上游 `xlsx/tests/calc_tests` 整个下载到临时目录，跑 `.build/debug/SkySheetChecks --compare-excel <目录>`，
它逐条列出和 Excel 不一样的（见 `docs/development.md`）。
