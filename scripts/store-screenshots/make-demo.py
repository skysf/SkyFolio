"""商店截图和官网截图用的示例项目：虚构咖啡店九月的销售表（Sales 原始数据、AI 写的 Summary）、一篇 Markdown 总结、一份菜单价目 CSV。
全是编的数字，不用作者的数据，也不是测试用的 Fixtures。只用 Python 标准库。用法：make-demo.py 输出文件夹 [--plain]
--plain 给 App Review 的样例文件包用（review-samples.sh）：Summary 不带「AI 写的」标记和紫色标签，Markdown 末尾不提截图。
iPhone、iPad 版没有 AI 功能，审核员在样例里看到 AI 标记会问 AI 在哪。"""
import json, random, sys, zipfile
from pathlib import Path
from xml.sax.saxutils import escape

plain = "--plain" in sys.argv[1:]
out = Path(next(a for a in sys.argv[1:] if a != "--plain")); out.mkdir(parents=True, exist_ok=True)
rng = random.Random(20261217)
stores = ["Campus", "Downtown", "Riverside", "Airport"]
products = [("Latte", 5.10), ("Americano", 3.80), ("Cold Brew", 4.70), ("Flat White", 4.90), ("Matcha Latte", 5.50), ("Mocha", 5.30)]
base = {"Campus": 1.25, "Downtown": 1.15, "Riverside": 0.9, "Airport": 0.8}
rows = []
for day in range(1, 31):
    for store in stores:
        name, price = products[(day + stores.index(store)) % len(products)]
        cups = int(rng.randint(70, 130) * base[store])
        rows.append((46265 + day, store, name, cups, round(cups * price, 2)))  # 46266 = 2026-09-01
n = len(rows); last = n + 1

def col(i):
    s = ""
    while True:
        s = chr(65 + i % 26) + s; i = i // 26 - 1
        if i < 0: return s

def cell(ref, value=None, style=0, formula=None):
    s = f' s="{style}"' if style else ""
    if formula is not None:
        v = "" if value is None else f"<v>{value}</v>"
        return f'<c r="{ref}"{s}><f>{escape(formula)}</f>{v}</c>'
    if isinstance(value, str):
        return f'<c r="{ref}"{s} t="inlineStr"><is><t>{escape(value)}</t></is></c>'
    if value is None:
        return f'<c r="{ref}"{s}/>'
    return f'<c r="{ref}"{s}><v>{value}</v></c>'

def sheet_xml(rows_xml, cols, extra_pr="", views="", merges=""):
    cols_xml = "<cols>" + "".join(f'<col min="{i+1}" max="{i+1}" width="{w}" customWidth="1"/>' for i, w in enumerate(cols)) + "</cols>"
    body = "".join(f'<row r="{r}"{ht}>{"".join(cs)}</row>' for r, ht, cs in rows_xml)
    return ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
            '<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
            'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">'
            f'{extra_pr}{views}<sheetFormatPr defaultRowHeight="18"/>{cols_xml}<sheetData>{body}</sheetData>{merges}</worksheet>')

# Styles: 1 header, 2 currency, 3 percent, 4 title, 5 subtitle, 6 bold text, 7 bold currency, 8 thousands, 9 date,
# 10 bold thousands, 11 bold percent, 12 currency 2dp, 13 bold currency 2dp, 14 section heading
styles = '''<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
<numFmts count="4"><numFmt numFmtId="164" formatCode="&quot;$&quot;#,##0"/><numFmt numFmtId="165" formatCode="0.0%"/><numFmt numFmtId="166" formatCode="yyyy-mm-dd"/><numFmt numFmtId="167" formatCode="&quot;$&quot;#,##0.00"/></numFmts>
<fonts count="6"><font><sz val="12"/><name val="Helvetica Neue"/></font><font><b/><sz val="12"/><name val="Helvetica Neue"/></font><font><b/><sz val="12"/><color rgb="FFFFFFFF"/><name val="Helvetica Neue"/></font><font><b/><sz val="18"/><color rgb="FF2C2E86"/><name val="Helvetica Neue"/></font><font><i/><sz val="12"/><color rgb="FF664E49"/><name val="Helvetica Neue"/></font><font><b/><sz val="13"/><color rgb="FF2C2E86"/><name val="Helvetica Neue"/></font></fonts>
<fills count="4"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill><fill><patternFill patternType="solid"><fgColor rgb="FF2C2E86"/><bgColor indexed="64"/></patternFill></fill><fill><patternFill patternType="solid"><fgColor rgb="FFF7E3C5"/><bgColor indexed="64"/></patternFill></fill></fills>
<borders count="2"><border><left/><right/><top/><bottom/><diagonal/></border><border><left/><right/><top style="thin"><color rgb="FF2C2E86"/></top><bottom/><diagonal/></border></borders>
<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>
<cellXfs count="15">
<xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>
<xf numFmtId="0" fontId="2" fillId="2" borderId="0" xfId="0" applyFont="1" applyFill="1"/>
<xf numFmtId="164" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>
<xf numFmtId="165" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>
<xf numFmtId="0" fontId="3" fillId="0" borderId="0" xfId="0" applyFont="1"/>
<xf numFmtId="0" fontId="4" fillId="0" borderId="0" xfId="0" applyFont="1"/>
<xf numFmtId="0" fontId="1" fillId="3" borderId="1" xfId="0" applyFont="1" applyFill="1" applyBorder="1"/>
<xf numFmtId="164" fontId="1" fillId="3" borderId="1" xfId="0" applyNumberFormat="1" applyFont="1" applyFill="1" applyBorder="1"/>
<xf numFmtId="3" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>
<xf numFmtId="166" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>
<xf numFmtId="3" fontId="1" fillId="3" borderId="1" xfId="0" applyNumberFormat="1" applyFont="1" applyFill="1" applyBorder="1"/>
<xf numFmtId="165" fontId="1" fillId="3" borderId="1" xfId="0" applyNumberFormat="1" applyFont="1" applyFill="1" applyBorder="1"/>
<xf numFmtId="167" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>
<xf numFmtId="167" fontId="1" fillId="3" borderId="1" xfId="0" applyNumberFormat="1" applyFont="1" applyFill="1" applyBorder="1"/>
<xf numFmtId="0" fontId="5" fillId="0" borderId="0" xfId="0" applyFont="1"/>
</cellXfs>
<cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>
</styleSheet>'''

# Sales (the original data)
sales = [(1, "", [cell(f"{c}1", h, 1) for c, h in zip("ABCDE", ["Date", "Store", "Product", "Cups", "Revenue"])])]
for i, (d, s, p, cups, rev) in enumerate(rows, start=2):
    sales.append((i, "", [cell(f"A{i}", d, 9), cell(f"B{i}", s), cell(f"C{i}", p), cell(f"D{i}", cups, 8), cell(f"E{i}", rev, 12)]))
sales_view = ('<sheetViews><sheetView workbookViewId="0"><pane ySplit="1" topLeftCell="A2" activePane="bottomLeft" state="frozen"/>'
              '<selection pane="bottomLeft" activeCell="A2" sqref="A2"/></sheetView></sheetViews>')
sales_xml = sheet_xml(sales, [14, 14, 16, 10, 13], views=sales_view)

# Summary (written by AI, formulas point at Sales)
B, C, D, E = (f"Sales!$B$2:$B${last}", f"Sales!$C$2:$C${last}", f"Sales!$D$2:$D${last}", f"Sales!$E$2:$E${last}")
tot_cups = sum(r[3] for r in rows); tot_rev = round(sum(r[4] for r in rows), 2)
summ = [(1, ' ht="30" customHeight="1"', [cell("A1", "Coffee shop · September 2026", 4)]),
        (2, "", [cell("A2", f"Sample data · from the {n} rows in Sales", 5)]),
        (4, "", [cell("A4", "By store", 14)]),
        (5, "", [cell(f"{c}5", h, 1) for c, h in zip("ABCDE", ["Store", "Cups", "Revenue", "Avg price", "Share"])])]
r = 6
for s in stores:
    cups = sum(x[3] for x in rows if x[1] == s); rev = round(sum(x[4] for x in rows if x[1] == s), 2)
    summ.append((r, "", [cell(f"A{r}", s), cell(f"B{r}", cups, 8, f"SUMIF({B},$A{r},{D})"),
                         cell(f"C{r}", rev, 2, f"SUMIF({B},$A{r},{E})"), cell(f"D{r}", round(rev / cups, 6), 12, f"C{r}/B{r}"),
                         cell(f"E{r}", round(rev / tot_rev, 6), 3, f"C{r}/$C${6+len(stores)}")])); r += 1
t = r
summ.append((t, "", [cell(f"A{t}", "Total", 6), cell(f"B{t}", tot_cups, 10, f"SUM(B6:B{t-1})"), cell(f"C{t}", tot_rev, 7, f"SUM(C6:C{t-1})"),
                     cell(f"D{t}", round(tot_rev / tot_cups, 6), 13, f"C{t}/B{t}"), cell(f"E{t}", 1, 11, f"SUM(E6:E{t-1})")]))
r = t + 2
summ.append((r, "", [cell(f"A{r}", "By product", 14)])); r += 1
summ.append((r, "", [cell(f"{c}{r}", h, 1) for c, h in zip("ABCDE", ["Product", "Cups", "Revenue", "Avg price", "Share"])])); r += 1
first = r
for p, _ in products:
    cups = sum(x[3] for x in rows if x[2] == p); rev = round(sum(x[4] for x in rows if x[2] == p), 2)
    summ.append((r, "", [cell(f"A{r}", p), cell(f"B{r}", cups, 8, f"SUMIF({C},$A{r},{D})"),
                         cell(f"C{r}", rev, 2, f"SUMIF({C},$A{r},{E})"), cell(f"D{r}", round(rev / cups, 6), 12, f"C{r}/B{r}"),
                         cell(f"E{r}", round(rev / tot_rev, 6), 3, f"C{r}/$C${t}")])); r += 1
summ_view = '<sheetViews><sheetView tabSelected="1" workbookViewId="0"><selection activeCell="C6" sqref="C6"/></sheetView></sheetViews>'
summ_xml = sheet_xml(summ, [18, 12, 14, 12, 10], extra_pr="" if plain else '<sheetPr><tabColor rgb="FFAF52DE"/></sheetPr>', views=summ_view)

ai = json.dumps({"c": "Claude Code", "m": "claude-opus-5-5", "t": "2026-12-17T08:00:00Z"}, sort_keys=True, separators=(",", ":"))
parts = {
 "[Content_Types].xml": '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/><Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/><Override PartName="/xl/worksheets/sheet2.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/><Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/><Override PartName="/docProps/custom.xml" ContentType="application/vnd.openxmlformats-officedocument.custom-properties+xml"/></Types>',
 "_rels/.rels": '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/custom-properties" Target="docProps/custom.xml"/></Relationships>',
 "xl/workbook.xml": '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><bookViews><workbookView activeTab="1"/></bookViews><sheets><sheet name="Sales" sheetId="1" r:id="rId1"/><sheet name="Summary" sheetId="2" r:id="rId2"/></sheets></workbook>',
 "xl/_rels/workbook.xml.rels": '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet2.xml"/><Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/></Relationships>',
 "xl/styles.xml": styles,
 "xl/worksheets/sheet1.xml": sales_xml,
 "xl/worksheets/sheet2.xml": summ_xml,
 "docProps/custom.xml": f'<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/custom-properties" xmlns:vt="http://schemas.openxmlformats.org/officeDocument/2006/docPropsVTypes"><property fmtid="{{D5CDD505-2E9C-101B-9397-08002B2CF9AE}}" pid="2" name="SkySheet.AI.2"><vt:lpwstr>{escape(ai)}</vt:lpwstr></property></Properties>',
}
if plain:  # 去掉标记 AI 作者的部件，连同它的内容类型和关系
    del parts["docProps/custom.xml"]
    parts["[Content_Types].xml"] = parts["[Content_Types].xml"].replace('<Override PartName="/docProps/custom.xml" ContentType="application/vnd.openxmlformats-officedocument.custom-properties+xml"/>', "")
    parts["_rels/.rels"] = parts["_rels/.rels"].replace('<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/custom-properties" Target="docProps/custom.xml"/>', "")
    assert "custom" not in parts["[Content_Types].xml"] + parts["_rels/.rels"]
with zipfile.ZipFile(out / "Coffee Sales.xlsx", "w", zipfile.ZIP_DEFLATED) as z:
    for name, text in parts.items():
        z.writestr(name, text)

by_store = []
for s in stores:
    rev = sum(x[4] for x in rows if x[1] == s)
    by_store.append(f"| {s} | ${rev:,.0f} | {rev / tot_rev:.1%} |")
whose = "SkyFolio" if plain else "SkyFolio's screenshots"
note = f"""# September review

Revenue reached **${tot_rev:,.0f}** from {tot_cups:,} cups. Campus led again, and Riverside grew the most.

## By store

| Store | Revenue | Share |
| :---- | ------: | ----: |
{chr(10).join(by_store)}

## Next steps

1. Order more oat milk for Riverside
2. Plan the October seasonal menu
3. Share the numbers with the store leads

> Sample notes for {whose}. The numbers come from the Summary sheet in *Coffee Sales.xlsx*.
"""
(out / "September Review.md").write_text(note)
# 菜单价目：让项目栏里除了表格、笔记、Word 还有一个 CSV。
menu = "Product,Size,Price\n" + "".join(f"{p},{'16 oz' if p == 'Cold Brew' else '8 oz' if p == 'Flat White' else '12 oz'},{price:.2f}\n"
                                         for p, price in products)
(out / "Menu Prices.csv").write_text(menu)
print("rows", n, "revenue", tot_rev, "cups", tot_cups)
