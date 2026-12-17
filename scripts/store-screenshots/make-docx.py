"""商店截图用的 Word 示例：虚构咖啡店的开店计划书（标题、段落、表格、列表）。只用 Python 标准库。用法：make-docx.py 输出.docx"""
import sys, zipfile
from xml.sax.saxutils import escape
out = sys.argv[1]
W = 'xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"'
def p(text, style=None, bold=False):
    ppr = f'<w:pPr><w:pStyle w:val="{style}"/></w:pPr>' if style else ''
    rpr = '<w:rPr><w:b/></w:rPr>' if bold else ''
    return f'<w:p>{ppr}<w:r>{rpr}<w:t xml:space="preserve">{escape(text)}</w:t></w:r></w:p>'
def bullet(text):
    return f'<w:p><w:pPr><w:pStyle w:val="ListBullet"/><w:numPr><w:ilvl w:val="0"/><w:numId w:val="1"/></w:numPr></w:pPr><w:r><w:t xml:space="preserve">{escape(text)}</w:t></w:r></w:p>'
def table(rows):
    def cell(t, head):
        rpr = '<w:rPr><w:b/></w:rPr>' if head else ''
        return f'<w:tc><w:tcPr><w:tcW w:w="2600" w:type="dxa"/></w:tcPr><w:p><w:r>{rpr}<w:t xml:space="preserve">{escape(t)}</w:t></w:r></w:p></w:tc>'
    border = ''.join(f'<w:{s} w:val="single" w:sz="4" w:space="0" w:color="BFBFBF"/>' for s in ["top","left","bottom","right","insideH","insideV"])
    body = ''.join('<w:tr>' + ''.join(cell(t, i == 0) for t in r) + '</w:tr>' for i, r in enumerate(rows))
    return f'<w:tbl><w:tblPr><w:tblW w:w="0" w:type="auto"/><w:tblBorders>{border}</w:tblBorders></w:tblPr><w:tblGrid>' + '<w:gridCol w:w="2600"/>' * len(rows[0]) + f'</w:tblGrid>{body}</w:tbl>'
body = ''.join([
    p("Riverside Opening Plan", "Title"),
    p("Sample document for SkyFolio's screenshots. The shop and its numbers are made up.", "Subtitle"),
    p("Why Riverside", "Heading1"),
    p("Riverside grew the most in September, and its morning queue is now the longest of our four stores. "
      "A second counter on the east side of the market would serve commuters who walk in from the new station."),
    p("Budget", "Heading1"),
    table([["Item", "Estimate", "Owner"], ["Lease deposit", "$12,000", "Dana"], ["Espresso machine", "$9,500", "Leo"],
           ["Fit-out and signage", "$14,000", "Mia"], ["Opening stock", "$3,200", "Leo"]]),
    p("Timeline", "Heading1"),
    bullet("October: sign the lease and order the machine"),
    bullet("November: fit-out, hire four baristas"),
    bullet("December: soft opening with the seasonal menu"),
    p("Open questions", "Heading2"),
    p("Do we keep the same menu as Riverside, or start with a shorter one for the first month?"),
])
document = f'<?xml version="1.0" encoding="UTF-8" standalone="yes"?><w:document {W}><w:body>{body}<w:sectPr><w:pgSz w:w="12240" w:h="15840"/><w:pgMar w:top="1440" w:right="1440" w:bottom="1440" w:left="1440" w:header="720" w:footer="720" w:gutter="0"/></w:sectPr></w:body></w:document>'
def style(sid, name, size, bold=False, color=None, based="Normal", space=120):
    c = f'<w:color w:val="{color}"/>' if color else ''
    b = '<w:b/>' if bold else ''
    return (f'<w:style w:type="paragraph" w:styleId="{sid}"><w:name w:val="{name}"/><w:basedOn w:val="{based}"/><w:qFormat/>'
            f'<w:pPr><w:spacing w:before="{space}" w:after="120"/></w:pPr><w:rPr>{b}{c}<w:sz w:val="{size}"/></w:rPr></w:style>')
styles = (f'<?xml version="1.0" encoding="UTF-8" standalone="yes"?><w:styles {W}>'
          '<w:docDefaults><w:rPrDefault><w:rPr><w:rFonts w:ascii="Calibri" w:hAnsi="Calibri"/><w:sz w:val="22"/></w:rPr></w:rPrDefault></w:docDefaults>'
          '<w:style w:type="paragraph" w:default="1" w:styleId="Normal"><w:name w:val="Normal"/><w:pPr><w:spacing w:after="160"/></w:pPr></w:style>'
          + style("Title", "Title", 52, True, "2C2E86", space=0) + style("Subtitle", "Subtitle", 24, False, "664E49", space=0)
          + style("Heading1", "heading 1", 32, True, "2C2E86", space=360) + style("Heading2", "heading 2", 26, True, "2C2E86", space=240)
          + '<w:style w:type="paragraph" w:styleId="ListBullet"><w:name w:val="List Bullet"/><w:basedOn w:val="Normal"/></w:style></w:styles>')
numbering = (f'<?xml version="1.0" encoding="UTF-8" standalone="yes"?><w:numbering {W}><w:abstractNum w:abstractNumId="0"><w:lvl w:ilvl="0">'
             '<w:start w:val="1"/><w:numFmt w:val="bullet"/><w:lvlText w:val="•"/><w:lvlJc w:val="left"/><w:pPr><w:ind w:left="720" w:hanging="360"/></w:pPr></w:lvl>'
             '</w:abstractNum><w:num w:numId="1"><w:abstractNumId w:val="0"/></w:num></w:numbering>')
ct = ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
      '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/>'
      '<Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>'
      '<Override PartName="/word/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml"/>'
      '<Override PartName="/word/numbering.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.numbering+xml"/></Types>')
rels = ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
        '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/></Relationships>')
doc_rels = ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
            '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>'
            '<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/numbering" Target="numbering.xml"/></Relationships>')
with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
    for name, text in [("[Content_Types].xml", ct), ("_rels/.rels", rels), ("word/document.xml", document), ("word/_rels/document.xml.rels", doc_rels),
                       ("word/styles.xml", styles), ("word/numbering.xml", numbering)]:
        z.writestr(name, text)
print("wrote", out)
