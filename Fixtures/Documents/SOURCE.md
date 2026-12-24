# 只读文档样例

- `Preview.md`、`FieldNotes.markdown`、`Signal.png` 是为 SkyFolio 自造的港口样例。第二个文本文件用带 BOM 的 UTF-16LE 和 CRLF，以便三端走真实的编码识别路径。
- `WordTable.docx`、`WordFootnotes.docx`、`WordComments.docx` 和 `WordStrict.docx` 分别取自 [mammoth.js 的合成测试数据](https://github.com/mwilliamson/mammoth.js/tree/5171a9072f8b7343ab1c9ed3a15d6d372cb59b67/test/test-data) 里的 `tables.docx`、`footnotes.docx`、`comments.docx`、`strict-format.docx`。保留原始字节，只改文件名。许可证见 [LICENSE-mammoth](LICENSE-mammoth)。
- `WordRevisions.docx` 取自 [docxtractr 的合成修订样例](https://github.com/hrbrmstr/docxtractr/blob/a2855a442d4bbe87232ebd3b023002d9e73bbc5b/inst/examples/trackchanges.docx)，只改文件名。该项目使用 [MIT](LICENSE-docxtractr)。
- Word 样例的 `docProps/app.xml` 都将生成软件记为 Microsoft Office Word。自检另拼一份自造数据，覆盖合并单元格、样式继承、自定义部件路径和多级编号。
- `HarborGuide.pdf` 是为 SkyFolio 自造的港口样例，由 `Sources/SkySheetChecks/PDFSamples.swift` 直接写 PDF 语法生成，不含任何真实数据，也没有内嵌字体。
  四页：普通页（网址链接、跳到第 3 页的链接、填了值的表单字段、一条批注）；转 90 度的泊位表；有裁剪框、原点不在 0 的页；只有一张图、没有文字层的「扫描」页。带五项目录，其中一项是子项。
  要改就改生成它的代码，再跑 `SkySheetChecks --write-pdf-sample Fixtures/Documents/HarborGuide.pdf`；自检逐字节核对两边一致。
- `Slides.pptx` 是 SkyFolio 自己生成的（`BlankPresentation.data(markdown:)`），内容全是编造的：封面、列表、表格、编号各一页。
