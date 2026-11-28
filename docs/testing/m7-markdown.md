# M7 Markdown 只读真机检查

样例都在 [Fixtures/Documents](../../Fixtures/Documents/SOURCE.md)。Mac、iPad、iPhone 各用一份相同的
`Preview.md`、`FieldNotes.markdown` 和同目录的 `Signal.png`，保留一份原始样例用于比较。

1. 在 Mac 用「File → Open…」和 Finder 的「打开方式」打开两份文稿。在 iPad、iPhone 用 SkyFolio 的「Open File…」从本地文件和 iCloud Drive 打开，也从 Files 交给 SkyFolio。
2. 核对 `Preview.md` 的标题、表格、清单、代码和脚注。原样 HTML 显示为文字，远程图片显示成链接。跨出文稿目录的相对图片点一下再加载。点文内锚点跳到标题，点相对 Markdown 链接打开 `FieldNotes.markdown`。
3. 在 `FieldNotes.markdown` 核对中文和本地图片。用同一个打开入口打开一份 xlsx 或 CSV 工作簿副本，核对表格窗口和编辑保存。
4. 在 Mac 用 `skyfolio` 的 `describe_document` 取目录和块编号，`read_document` 读「Tide Log」和 `t1`，`find_in_document` 搜索「eastern pier」。
   确认界面有已读紫线，`show` 能定位，保存和另存菜单禁用。关闭后逐一将文稿副本和原样例用 `cmp` 比较。
