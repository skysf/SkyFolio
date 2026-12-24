import Foundation

/// 编辑页面的壳：白纸放在跟着系统外观走的桌面上。文档里写死的颜色都是按白纸配的，纸不跟着变黑。
enum EditorPageStyle {
    /// 两种文件共用的：段落、编号、整体算一个字的东西、AI 的标记。
    private static let shared = """
        :root{color-scheme:light dark;--desk:#ececee}
        @media (prefers-color-scheme:dark){:root{--desk:#1c1c1e}}
        html{background:var(--desk);-webkit-text-size-adjust:100%}
        body{margin:0}
        p{margin:0;white-space:pre-wrap;overflow-wrap:break-word;tab-size:36pt;min-height:1em}
        p[data-m]::before{content:attr(data-m);display:inline-block;box-sizing:border-box;min-width:var(--hang);padding-inline-end:.3em;text-indent:0;white-space:pre;
          font-weight:var(--mark);color:var(--mark-color);font-size:var(--mark-size)}
        .link{color:#0563c1;text-decoration:underline;cursor:text}
        .box{display:inline-block;max-width:100%;box-sizing:border-box;border:1px solid #c8c8cc;border-radius:4px;padding:1px 7px;background:#f4f4f6;color:#48484a;white-space:pre-wrap;text-indent:0;cursor:default}
        [data-k],[data-x]{scroll-margin:24px}
        .ai-read{box-shadow:-3px 0 #b899dd} .ai-changed{background-color:rgba(175,82,222,.16)!important} .ai-selected{outline:2px solid #b899dd;outline-offset:3px}
        """

    private static func page(_ style: String, viewport: String = "", body: String) -> String {
        """
        <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1\(viewport)">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src skyfolio-part:; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
        <style>
        \(shared)
        \(style)
        </style></head><body>\(body)</body></html>
        """
    }

    /// 一页一张卡片，从上往下排。卡片里的坐标都是磅，整张按 `--s` 缩放到窗口的宽。
    static let deck = page("""
        #page{counter-reset:slide;padding:20px 0 60px;--s:1;--back:1;outline:none;-webkit-user-select:none;user-select:none}
        .card{counter-increment:slide;position:relative;width:calc(var(--w)*var(--s));margin:0 auto 26px}
        .frame{position:relative;width:calc(var(--w)*var(--s));height:calc(var(--h)*var(--s));box-shadow:0 1px 5px rgba(0,0,0,.25)}
        .tag{position:absolute;right:100%;margin-right:7px;top:2px;font:600 12px -apple-system;color:#8e8e93} .tag::before{content:counter(slide)}
        @media (max-width:600px){.tag{position:static;margin:0 0 4px 2px}}
        .hidden-slide .frame{opacity:.45} .hidden-slide .tag::after{content:" ⊘"}
        .stage{position:absolute;left:0;top:0;width:var(--w);height:var(--h);transform:scale(var(--s));transform-origin:0 0}
        .slide{position:relative;width:100%;height:100%;overflow:hidden;color-scheme:light;color:#000}
        .shapes{position:absolute;inset:0} .shape{position:absolute;box-sizing:border-box} .under{pointer-events:none}
        .group{position:absolute;inset:0;transform-origin:0 0}
        .outline{position:absolute;inset:0;width:100%;height:100%;overflow:visible}
        .text{position:relative;box-sizing:border-box;min-height:100%;display:flex;flex-direction:column;outline:none;overflow-wrap:break-word;-webkit-user-select:text;user-select:text;cursor:text;caret-color:currentColor}
        .text p{width:100%;box-sizing:border-box} .text.nowrap{width:max-content;min-width:100%} .text.nowrap p{white-space:pre} .text .number::before{content:counter(slide)}
        .text.blank::before{content:attr(data-hint);position:absolute;left:0;right:0;padding:inherit;text-align:center;color:rgba(110,110,115,.75);font:20pt -apple-system;pointer-events:none;inset-block:0;display:flex;align-items:center;justify-content:center}
        .text.blank::after{content:"";position:absolute;inset:0;border:calc(1px*var(--back)) dashed rgba(110,110,115,.55);pointer-events:none}
        .crop{position:absolute;inset:0;overflow:hidden} .crop img{position:absolute;max-width:none;pointer-events:none;-webkit-touch-callout:none}
        .shape>.box{position:absolute;inset:0;display:flex;align-items:center;justify-content:center;font:14pt -apple-system}
        .shape table{width:100%;border-collapse:collapse;table-layout:fixed} .shape td{overflow-wrap:break-word} .cell{min-height:0}
        .notes{margin-top:6px;padding:7px 10px;border-radius:5px;background:rgba(127,127,132,.13);color-scheme:light dark} .notes .text{min-height:1.4em;caret-color:auto} .notes p{font-size:13px!important}
        .label{font:600 11px -apple-system;color:#8e8e93;margin-bottom:2px}
        button.add{all:unset;margin-top:5px;font:12px -apple-system;color:#8e8e93;cursor:pointer;padding:3px 2px}
        .grip{position:absolute;box-sizing:border-box;pointer-events:none;touch-action:none;outline:calc(1px*var(--back)) solid rgba(10,100,216,.55)} .grip.picked{outline:calc(1.5px*var(--back)) solid #0a64d8}
        .grip i{position:absolute;pointer-events:auto;cursor:move;touch-action:none} .grip.solid{pointer-events:auto;cursor:move}
        .grip i.n,.grip i.s{left:0;right:0;height:calc(12px*var(--back))} .grip i.e,.grip i.w{top:0;bottom:0;width:calc(12px*var(--back))}
        .grip i.n{bottom:100%;margin-bottom:calc(-4px*var(--back))} .grip i.s{top:100%;margin-top:calc(-4px*var(--back))} .grip i.w{right:100%;margin-right:calc(-4px*var(--back))} .grip i.e{left:100%;margin-left:calc(-4px*var(--back))}
        .grip b{position:absolute;width:calc(9px*var(--back));height:calc(9px*var(--back));margin:calc(-5px*var(--back)) 0 0 calc(-5px*var(--back));box-sizing:border-box;background:#fff;border:calc(1.5px*var(--back)) solid #0a64d8;border-radius:50%;pointer-events:auto;touch-action:none}
        .grip b::after{content:"";position:absolute;inset:calc(-9px*var(--back))}
        .grip b[data-at*=n]{top:0} .grip b[data-at*=s]{top:100%} .grip b[data-at*=w]{left:0} .grip b[data-at*=e]{left:100%} .grip b[data-at=n],.grip b[data-at=s]{left:50%} .grip b[data-at=e],.grip b[data-at=w]{top:50%}
        .grip b[data-at=nw],.grip b[data-at=se]{cursor:nwse-resize} .grip b[data-at=ne],.grip b[data-at=sw]{cursor:nesw-resize} .grip b[data-at=n],.grip b[data-at=s]{cursor:ns-resize} .grip b[data-at=e],.grip b[data-at=w]{cursor:ew-resize}
        """, body: "<div id=\"page\"></div>")

    static func document(width: Double, margin: Double) -> String {
        page("""
        #page{color-scheme:light;box-sizing:border-box;max-width:\(width + margin * 2)pt;margin:18px auto 40px;padding:\(margin * 0.8)pt min(\(margin)pt,8vw);background:#fff;color:#000;
          box-shadow:0 1px 5px rgba(0,0,0,.22);min-height:calc(100vh - 58px);outline:none;caret-color:#0a64d8;-webkit-line-break:after-white-space}
        @media (max-width:600px){#page{margin:0;padding:18px 16px 45vh;box-shadow:none;min-height:100vh}}
        .note{vertical-align:super;font-size:.65em;line-height:0;color:#0563c1}
        .notes{border-top:1px solid #b5b5b8;margin-top:24pt;padding-top:6pt}
        header,footer{opacity:.62} header{border-bottom:1px dashed #c8c8cc;margin-bottom:12pt;padding-bottom:4pt} footer{border-top:1px dashed #c8c8cc;margin-top:18pt;padding-top:4pt}
        .break{display:block;height:0;border-top:1px dashed #8e8e93;margin:10px 0} .break.column{width:30%}
        p.section{border-bottom:3px double #b5b5b8;padding-bottom:4pt}
        div.box{display:block;margin:6pt 0} .frame{display:block;margin:4pt 0} .fixed{background:#eef3fb}
        .picture{text-indent:0} .picture img{max-width:100%;height:auto;vertical-align:bottom}
        .picture.left{float:left;margin:0 9pt 4pt 0} .picture.right{float:right;margin:0 0 4pt 9pt}
        .table{overflow-x:auto;margin:2pt 0;clear:both} table{border-collapse:collapse} td{vertical-align:top;overflow-wrap:anywhere;min-width:8px} td.gap{border:0}
        """, body: "<div id=\"page\" data-edit spellcheck=\"true\"></div>")
    }
}
