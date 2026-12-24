# IronCalc 公式对照

`arithmetic.xlsx` 来自 IronCalc 提交 `f93662006b8fb1c401dc870bbda26c5d60ac6037` 的 `xlsx/tests/calc_tests/arithmetic.xlsx`，按上游提供的 MIT 许可证使用，文件字节与上游一致。[上游文件](https://github.com/ironcalc/IronCalc/blob/f93662006b8fb1c401dc870bbda26c5d60ac6037/xlsx/tests/calc_tests/arithmetic.xlsx)

用第一张表 C2、D2 和 E2 的缓存值作对照。跨表公式和编辑在自检新建的表中进行，写出的工作簿放在临时目录。

## 表格引用（2026-12-24 加）

来自提交 `119aada6d72f81a0412032816835578c17e5cd83`，同样按 MIT 许可证使用，文件字节与上游一致。都由 Mac 版 Excel 16 保存，缓存值是 Excel 算的。

| 文件 | 上游路径 | 用来对照 |
|---|---|---|
| `tables.xlsx` | `xlsx/tests/calc_test_no_export/tables.xlsx` | 9 个表格，189 条表格引用：各个部分、列范围、`#This Row`、列名里的特殊字符、小计和筛选 |
| `tables_issue_1735.xlsx` | `xlsx/tests/calc_tests/tables_issue_1735.xlsx` | 几个部分合用（表头加数据、数据加合计），表格没有合计行的时候 |
