import Foundation

/// 编辑页面的壳：一张白纸放在跟着系统外观走的桌面上。文档里写死的颜色都是按白纸配的，纸不跟着变黑。
enum EditorPageStyle {
    static func shell(width: Double, margin: Double) -> String {
        """
        <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src skyfolio-part:; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
        <style>
        :root{color-scheme:light dark;--desk:#ececee}
        @media (prefers-color-scheme:dark){:root{--desk:#1c1c1e}}
        html{background:var(--desk);-webkit-text-size-adjust:100%}
        body{margin:0}
        #page{color-scheme:light;box-sizing:border-box;max-width:\(width + margin * 2)pt;margin:18px auto 40px;padding:\(margin * 0.8)pt min(\(margin)pt,8vw);background:#fff;color:#000;
          box-shadow:0 1px 5px rgba(0,0,0,.22);min-height:calc(100vh - 58px);outline:none;caret-color:#0a64d8;-webkit-line-break:after-white-space}
        @media (max-width:600px){#page{margin:0;padding:18px 16px 45vh;box-shadow:none;min-height:100vh}}
        p{margin:0;white-space:pre-wrap;overflow-wrap:break-word;tab-size:36pt;min-height:1em}
        p[data-m]::before{content:attr(data-m);display:inline-block;box-sizing:border-box;min-width:var(--hang);padding-inline-end:.3em;text-indent:0;white-space:pre;
          font-weight:var(--mark);color:var(--mark-color);font-size:var(--mark-size)}
        .link{color:#0563c1;text-decoration:underline;cursor:text}
        .note{vertical-align:super;font-size:.65em;line-height:0;color:#0563c1}
        .notes{border-top:1px solid #b5b5b8;margin-top:24pt;padding-top:6pt}
        header,footer{opacity:.62} header{border-bottom:1px dashed #c8c8cc;margin-bottom:12pt;padding-bottom:4pt} footer{border-top:1px dashed #c8c8cc;margin-top:18pt;padding-top:4pt}
        .break{display:block;height:0;border-top:1px dashed #8e8e93;margin:10px 0} .break.column{width:30%}
        p.section{border-bottom:3px double #b5b5b8;padding-bottom:4pt}
        .box{display:inline-block;max-width:100%;box-sizing:border-box;border:1px solid #c8c8cc;border-radius:4px;padding:1px 7px;background:#f4f4f6;color:#48484a;white-space:pre-wrap;text-indent:0;cursor:default}
        div.box{display:block;margin:6pt 0} .frame{display:block;margin:4pt 0} .fixed{background:#eef3fb}
        .picture{text-indent:0} .picture img{max-width:100%;height:auto;vertical-align:bottom}
        .picture.left{float:left;margin:0 9pt 4pt 0} .picture.right{float:right;margin:0 0 4pt 9pt}
        .table{overflow-x:auto;margin:2pt 0;clear:both} table{border-collapse:collapse} td{vertical-align:top;overflow-wrap:anywhere;min-width:8px} td.gap{border:0}
        [data-k]{scroll-margin:24px}
        .ai-read{box-shadow:-3px 0 #b899dd} .ai-changed{background-color:rgba(175,82,222,.16)!important} .ai-selected{outline:2px solid #b899dd;outline-offset:3px}
        </style></head><body><div id="page" spellcheck="true"></div></body></html>
        """
    }
}
