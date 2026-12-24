/// 编辑页面里的脚本，跑在 App 自己的脚本域里；文档里的脚本一律禁用。
///
/// 分工：打字让系统直接写进网页（输入法、听写、自动更正要靠它），写完把这一段的文字发给 App；回车、跨段删除、粘贴、改格式
/// 这些会动到结构的，拦下来发给 App，由它改文档、发回要换的几块。网页从不自己拆并段落，所以画面永远是文档的样子。
///
/// Word 整页是一块能写字的地方；PPT 每个文本框、表格的每一格各是一块，选形状、拖动这些在 SlideScript 里，经 `deck` 接进来。
enum EditorScript {
    static let source = #"""
    (() => {
      const root = document.getElementById("page");
      const bridge = window.webkit.messageHandlers.skyfolioEditor;
      let unanswered = 0;          // 发给 App、还没回话的
      const host = { postMessage(message) { unanswered += 1; return bridge.postMessage(message).finally(() => { unanswered -= 1; }); } };
      const FILLER = /\uFEFF/g;
      let editable = false;
      let busy = false;            // 结构上的改动还没换完：这时再来的输入排队
      const waiting = [];
      let composing = false;
      let replaced = null;         // 选中好几段时开始用输入法拼字
      let before = null;           // 系统写字之前这一段的内容
      let sequence = 0;
      const dirty = new Set();     // 系统在里面写过字的那几段
      let pending = false;         // 没选字先按了格式，下一个字由 App 来写
      let marks = { read: new Set(), changed: new Set(), selected: null };

      const isDeck = !root.hasAttribute("data-edit");
      const hosts = () => isDeck ? root.querySelectorAll("[data-edit]") : [root];
      const hostOf = node => ((node?.nodeType === 1 ? node : node?.parentElement) ?? null)?.closest("[data-edit]") ?? null;
      function openHosts() {
        const wanted = editable ? "true" : "false";
        for (const host of hosts()) if (host.contentEditable !== wanted) host.contentEditable = wanted;
      }

      const paragraphOf = node => (node && (node.nodeType === 1 ? node : node.parentElement) || null)?.closest("p[data-k]") ?? null;
      const key = p => Number(p.dataset.k);
      const byKey = k => root.querySelector(`p[data-k="${k}"]`);

      // 段落里的叶子：文字，和整体算一个字的（图片、脚注号）。
      function pieces(p) {
        const out = [];
        (function visit(node) {
          for (const child of node.childNodes) {
            if (child.nodeType === 3) out.push({ node: child, text: child.data.replace(FILLER, ""), atom: false });
            else if (child.nodeType === 1) {
              if (child.hasAttribute("data-a")) out.push({ node: child, text: "\uFFFC", atom: true });
              else if (child.tagName !== "BR") visit(child);
            }
          }
        })(p);
        return out;
      }
      const read = p => pieces(p).map(piece => piece.text).join("");

      // 每段格式里各有几个字；落在外面的记成 -1，让 App 重画。
      function spans(p) {
        const out = [];
        for (const child of p.childNodes) {
          if (child.nodeType === 3) { if (child.data.replace(FILLER, "")) out.push(-1); }
          else if (child.nodeType === 1 && !child.hasAttribute("data-a") && child.tagName !== "BR") {
            const plain = child.hasAttribute("data-r") && ![...child.children].some(inner => inner.tagName !== "BR");
            out.push(plain ? child.textContent.replace(FILLER, "").length : -1);
          }
        }
        return out;
      }

      const isBefore = (piece, range) => {
        const own = document.createRange();
        own.selectNode(piece.node);
        return range.compareBoundaryPoints(Range.END_TO_END, own) >= 0;
      };
      function offsetIn(p, node, at) {
        const atom = (node.nodeType === 1 ? node : node.parentElement)?.closest("[data-a]");
        if (atom && p.contains(atom)) { node = atom.parentNode; at = [...node.childNodes].indexOf(atom) + 1; }
        const range = document.createRange();
        range.setStart(p, 0);
        range.setEnd(node, at);
        let total = 0;
        for (const piece of pieces(p)) {
          if (piece.node === node) return total + node.data.slice(0, at).replace(FILLER, "").length;
          if (!isBefore(piece, range)) break;
          total += piece.text.length;
        }
        return total;
      }
      function pointAt(k, offset) {
        const p = byKey(k);
        if (!p) return null;
        const all = pieces(p);
        let left = offset;
        for (let index = 0; index < all.length; index += 1) {
          const { node, text, atom } = all[index];
          if (atom) {
            const position = [...node.parentNode.childNodes].indexOf(node);
            if (left === 0) return [node.parentNode, position];
            left -= 1;
            if (left === 0 && (index + 1 === all.length || all[index + 1].atom)) return [node.parentNode, position + 1];
            continue;
          }
          if (left <= text.length) {
            let real = 0;
            for (let seen = 0; real < node.data.length && seen < left; real += 1) if (node.data[real] !== "\uFEFF") seen += 1;
            return [node, real];
          }
          left -= text.length;
        }
        const span = p.querySelector("[data-r]") ?? p;
        const last = all[all.length - 1];
        return last && !last.atom ? [last.node, last.node.data.length] : [span, 0];
      }

      function locate(node, at, isEnd) {
        const p = paragraphOf(node);
        if (p && root.contains(p)) return { p, o: offsetIn(p, node, at) };
        // 落在两段之间或者表格的壳上：取挨着的那一段。
        const scope = hostOf(node);
        if (!scope) return null;
        const point = document.createRange();
        point.setStart(node, at);
        const all = [...scope.querySelectorAll("p[data-k]")];
        if (isEnd) {
          const last = all.findLast(item => { const own = document.createRange(); own.selectNode(item); return point.compareBoundaryPoints(Range.START_TO_END, own) >= 0 || point.compareBoundaryPoints(Range.START_TO_START, own) > 0; });
          return last ? { p: last, o: read(last).length } : null;
        }
        const next = all.find(item => { const own = document.createRange(); own.selectNode(item); return point.compareBoundaryPoints(Range.START_TO_START, own) <= 0; }) ?? all[all.length - 1];
        return next ? { p: next, o: 0 } : null;
      }
      // `whole`：连选中的段落标记一起算。三击选中一段时系统把结尾放在下一段开头，打字、改格式时不能连累下一段。
      function current(whole = false) {
        const selection = window.getSelection();
        if (!selection.rangeCount) return null;
        const range = selection.getRangeAt(0);
        if (!root.contains(range.startContainer)) return null;
        const start = locate(range.startContainer, range.startOffset, false);
        let end = range.collapsed ? start : locate(range.endContainer, range.endOffset, true);
        if (!start || !end) return null;
        if (!whole && end.o === 0 && end.p !== start.p) {
          const all = [...hostOf(start.p).querySelectorAll("p[data-k]")];
          const previous = all[all.indexOf(end.p) - 1];
          if (previous) end = { p: previous, o: read(previous).length };
        }
        return { start: [key(start.p), start.o], end: [key(end.p), end.o] };
      }
      function select(start, end) {
        const from = pointAt(...start), to = pointAt(...end);
        if (!from || !to) return;
        const host = hostOf(from[0]);
        if (isDeck && editable && host && document.activeElement !== host) host.focus({ preventScroll: true });
        window.getSelection().setBaseAndExtent(from[0], from[1], to[0], to[1]);
        reveal();
      }
      function reveal() {
        const selection = window.getSelection();
        if (!selection.rangeCount) return;
        const range = selection.getRangeAt(0).cloneRange();
        range.collapse(false);
        const box = range.getClientRects()[0] ?? paragraphOf(range.startContainer)?.getBoundingClientRect();
        const view = window.visualViewport;
        const height = view ? view.height : window.innerHeight;
        if (!box) return;
        if (box.bottom > height - 24) window.scrollBy(0, box.bottom - height + 60);
        else if (box.top < 8) window.scrollBy(0, box.top - 40);
      }

      function send(message) {
        busy = true;
        // 换的时候万一出错，也得把排着队的放行，不然键盘就再也没反应了。
        host.postMessage(message).then(apply).catch(() => {}).then(() => {
          busy = false;
          while (!busy && waiting.length) waiting.shift()();
          if (!busy) report();
        });
      }
      const later = job => { if (busy) waiting.push(job); else job(); };
      const act = (type, extra = {}, whole = false) => later(() => {
        const range = current(whole);
        if (range) { pending = false; send({ type, ...range, ...extra }); }
      });

      const child = (box, k) => box.querySelector(`:scope > [data-k="${k}"], :scope > [data-x="${k}"]`);
      function apply(reply) {
        if (!reply) return;
        if (reply.pending) { pending = true; return; }
        if (typeof reply.html === "string") { root.innerHTML = reply.html; dirty.clear(); before = null; }
        for (const patch of reply.patches ?? []) {
          const box = root.querySelector(`[data-c="${patch.container}"]`);
          // 页面上没有这一层：画面和文档对不上了，整页重来。
          if (!box) { host.postMessage({ type: "refresh" }).then(apply, () => {}); return; }
          for (const k of patch.remove) child(box, k)?.remove();
          const holder = document.createElement("template");
          holder.innerHTML = patch.html;
          const after = patch.after === null ? null : child(box, patch.after);
          box.insertBefore(holder.content, after ? after.nextSibling : box.firstChild);
        }
        for (const [k, marker] of Object.entries(reply.markers ?? {})) {
          const p = byKey(k);
          if (!p) continue;
          if (marker) p.dataset.m = marker; else delete p.dataset.m;
        }
        if (reply.tidy) {
          const p = byKey(reply.tidy);
          if (p && read(p) === reply.tidyText.replace(FILLER, "\u2060") && paragraphOf(window.getSelection().focusNode) !== p) p.outerHTML = reply.tidyHTML;
        }
        if (isDeck) openHosts();
        paint();
        if (reply.start) select(reply.start, reply.end);
        if ("object" in reply) deck?.pick(reply.object);
        deck?.applied();
      }

      // 系统写过字的段落，光标离开、又停了一会儿以后，换成标准的画法。
      let tidying = 0;
      function tidy() {
        clearTimeout(tidying);
        tidying = setTimeout(() => {
          if (composing || busy || before) return tidy();
          const here = paragraphOf(window.getSelection().focusNode);
          for (const p of [...dirty]) {
            if (p === here) continue;
            dirty.delete(p);
            if (root.contains(p)) host.postMessage({ type: "tidy", paragraph: key(p) }).then(reply => { if (!composing && !busy) apply(reply); }, () => {});
          }
        }, 800);
      }

      const remember = p => { if (!before || before.k !== key(p)) before = { k: key(p), text: read(p) }; };
      function sync() {
        if (!before) return;
        const { k, text } = before;
        before = null;
        const p = byKey(k);
        const after = p ? read(p) : null;
        if (after === text) return;
        if (after === null) { send({ type: "text", paragraph: k, before: "\u0000", after: "", offset: 0, spans: [] }); return; }
        const range = current();
        const offset = range && range.end[0] === k ? range.end[1] : after.length;
        dirty.add(p);
        const mine = ++sequence;
        host.postMessage({ type: "text", paragraph: k, before: text, after, offset, spans: spans(p) }).then(reply => {
          // 又打了新的字：以最后那次的回话为准。
          if (mine === sequence && !composing && !busy) apply(reply);
        }, () => {});
      }

      const hasAtom = range => {
        const holder = range.commonAncestorContainer;
        const inside = holder.nodeType === 1 ? [...holder.querySelectorAll("[data-a]")] : [];
        return inside.some(atom => range.intersectsNode(atom)) || !!(holder.nodeType === 1 ? holder : holder.parentElement)?.closest("[data-a]");
      };
      function target(event) {
        const given = event.getTargetRanges?.()[0];
        const range = document.createRange();
        if (given) {
          range.setStart(given.startContainer, given.startOffset);
          range.setEnd(given.endContainer, given.endOffset);
        } else if (window.getSelection().rangeCount) return window.getSelection().getRangeAt(0).cloneRange();
        return range;
      }

      root.addEventListener("beforeinput", event => {
        const type = event.inputType;
        tap = null;
        if (type === "insertCompositionText" || type === "deleteCompositionText" || type === "insertFromComposition") return;
        if (!editable) { event.preventDefault(); return; }
        const collapsed = window.getSelection().isCollapsed;
        if (type === "insertText" || type === "insertReplacementText") {
          const text = event.data ?? event.dataTransfer?.getData("text/plain") ?? "";
          // 有的键盘不先发按键，直接送来一个制表符。
          if (text === "\t") { event.preventDefault(); act("tab"); return; }
          const range = target(event);
          const p = paragraphOf(range.startContainer);
          const simple = p && p === paragraphOf(range.endContainer) && !pending && !busy && !/[\r\n]/.test(text) && !hasAtom(range);
          if (simple) { remember(p); return; }
          event.preventDefault();
          if (!text) return;
          if (type === "insertReplacementText") window.getSelection().setBaseAndExtent(range.startContainer, range.startOffset, range.endContainer, range.endOffset);
          act("insert", { data: text });
          return;
        }
        if (type.startsWith("delete")) {
          const range = target(event);
          const start = locate(range.startContainer, range.startOffset, false), end = locate(range.endContainer, range.endOffset, true);
          const backward = type.endsWith("Backward") || type === "deleteContent" || type === "deleteByCut";
          if (!start || !end) { event.preventDefault(); return; }
          if (start.p === end.p && start.o < end.o) {
            const native = !busy && !hasAtom(range) && read(start.p).length > end.o - start.o && type !== "deleteByCut" && type !== "deleteByDrag";
            if (native) { remember(start.p); return; }
            event.preventDefault();
            later(() => { send({ type: "delete", start: [key(start.p), start.o], end: [key(end.p), end.o] }); });
            return;
          }
          event.preventDefault();
          if (collapsed) act(backward ? "backward" : "forward"); else act("delete", {}, true);
          return;
        }
        event.preventDefault();
        switch (type) {
          case "insertParagraph": act("break"); break;
          case "insertLineBreak": act("insert", { data: "\n" }); break;
          case "historyUndo": later(() => host.postMessage({ type: "undo" })); break;
          case "historyRedo": later(() => host.postMessage({ type: "redo" })); break;
          case "formatBold": act("format", { data: "bold" }); break;
          case "formatItalic": act("format", { data: "italic" }); break;
          case "formatUnderline": act("format", { data: "underline" }); break;
          case "formatStrikeThrough": act("format", { data: "strike" }); break;
          default: break;
        }
      });
      root.addEventListener("input", event => {
        // 已经空了的一块里再按退格，WebKit 有时不先打招呼（beforeinput）就把最后那一段也删了：整页重来。
        const scope = hostOf(event.target);
        if (scope && !scope.querySelector("p[data-k]")) { before = null; send({ type: "refresh" }); return; }
        deck?.typed(event.target);
        if (!composing) sync();
      });

      root.addEventListener("compositionstart", event => {
        composing = true;
        replaced = null;
        deck?.typed(event.target, true);
        host.postMessage({ type: "composing", on: true });
        const range = current();
        if (!range) return;
        const live = window.getSelection().getRangeAt(0);
        // 选中的跨了段、含着图：系统会自己拆并段落。记下来，拼完由 App 重做一遍、整页重画。
        if (range.start[0] !== range.end[0] || hasAtom(live) || pending) replaced = range;
        else { const p = byKey(range.start[0]); if (p) remember(p); }
      });
      root.addEventListener("compositionend", event => {
        composing = false;
        host.postMessage({ type: "composing", on: false });
        if (replaced) {
          const range = replaced;
          replaced = null;
          before = null;
          pending = false;
          later(() => send({ type: "insert", data: event.data ?? "", redraw: true, ...range }));
          return;
        }
        const p = before ? byKey(before.k) : null;
        sync();
        // 有的系统在 compositionend 之后才把最后的字写进来：晚一点再对一次。
        if (p) {
          remember(p);
          setTimeout(() => { if (!composing) sync(); }, 0);
        }
      });

      document.addEventListener("keydown", event => {
        if (event.isComposing || event.keyCode === 229 || !editable) return;
        const command = event.metaKey || (event.ctrlKey && !/Mac|iPhone|iPad/.test(navigator.platform));
        if (deck?.key(event, command)) { event.preventDefault(); return; }
        if (event.key === "Tab" && !command && !event.altKey) {
          event.preventDefault();
          act("tab", { back: event.shiftKey });
        } else if (event.key === "Backspace" && !command && !event.altKey && window.getSelection().isCollapsed) {
          const range = current();
          if (range && range.start[1] === 0) { event.preventDefault(); act("backward"); }
        } else if (command && !event.altKey && !event.shiftKey && "biu".includes(event.key.toLowerCase())) {
          event.preventDefault();
          act("format", { data: { b: "bold", i: "italic", u: "underline" }[event.key.toLowerCase()] });
        } else if (command && event.key.toLowerCase() === "z") {
          event.preventDefault();
          later(() => host.postMessage({ type: event.shiftKey ? "redo" : "undo" }));
        }
      });

      // 复制：文字一段一行；带格式的那份去掉页面自己的标记。
      function copied() {
        const selection = window.getSelection();
        const range = current();
        if (!range || selection.isCollapsed) return null;
        const holder = document.createElement("div");
        holder.append(selection.getRangeAt(0).cloneContents());
        for (const node of holder.querySelectorAll("*")) for (const name of ["data-k", "data-c", "data-r", "data-a", "data-m", "data-x", "data-edit", "data-hint", "contenteditable", "role", "aria-level"]) node.removeAttribute(name);
        const all = [...(hostOf(selection.anchorNode) ?? root).querySelectorAll("p[data-k]")];
        const first = all.findIndex(p => key(p) === range.start[0]), last = all.findIndex(p => key(p) === range.end[0]);
        const lines = all.slice(first, last + 1).map((p, index, list) => {
          let text = read(p);
          if (index === list.length - 1) text = text.slice(0, range.end[1]);
          if (index === 0) text = text.slice(range.start[1]);
          return text.replace(/\uFFFC/g, "");
        });
        return { text: lines.join("\n"), html: holder.innerHTML };
      }
      for (const type of ["copy", "cut"]) root.addEventListener(type, event => {
        const content = copied();
        if (!content || !event.clipboardData) return;
        event.preventDefault();
        event.clipboardData.setData("text/plain", content.text);
        event.clipboardData.setData("text/html", content.html);
        if (type === "cut" && editable) act("delete", {}, true);
      });

      // 粘贴来的网页拆成一块一块：段落、标题、列表、表格，和字上的粗体、斜体、链接。别的样子不要。
      function blocksFrom(html) {
        const page = new DOMParser().parseFromString(html, "text/html");
        const out = [];
        let open = null;
        const start = (kind, level) => { open = { kind, level, runs: [] }; out.push(open); };
        const isBlock = tag => /^(P|DIV|LI|H[1-6]|BLOCKQUOTE|PRE|SECTION|ARTICLE|UL|OL|DL|DT|DD|TABLE|TR|TD|TH|HEADER|FOOTER|MAIN|FIGURE|HR)$/.test(tag);
        function style(node, look) {
          const next = { ...look };
          const tag = node.tagName, css = node.style;
          if (tag === "B" || tag === "STRONG" || tag === "TH") next.b = true;
          if (tag === "I" || tag === "EM") next.i = true;
          if (tag === "U" || tag === "INS") next.u = true;
          if (tag === "S" || tag === "DEL" || tag === "STRIKE") next.s = true;
          if (tag === "A" && /^(https?|mailto):/i.test(node.getAttribute("href") ?? "")) next.a = node.getAttribute("href");
          if (css.fontWeight) next.b = css.fontWeight === "bold" || Number(css.fontWeight) >= 600;
          if (css.fontStyle) next.i = css.fontStyle === "italic";
          const line = css.textDecorationLine || css.textDecoration || "";
          if (line.includes("underline") && !next.a) next.u = true;
          if (line.includes("line-through")) next.s = true;
          return next;
        }
        function runs(node, look, keep, into) {
          for (const child of node.childNodes) {
            if (child.nodeType === 3) {
              const text = keep ? child.data.replace(/\r\n?/g, "\n") : child.data.replace(/[\t\n\r ]+/g, " ");
              if (text) into.push({ t: text, ...look });
            } else if (child.nodeType === 1 && !/^(STYLE|SCRIPT|TITLE|META|LINK)$/.test(child.tagName)) {
              if (child.tagName === "BR") into.push({ t: "\n", ...look });
              else runs(child, style(child, look), keep || /pre/.test(child.style.whiteSpace), into);
            }
          }
        }
        function walk(node, look, list, depth, keep) {
          for (const child of node.childNodes) {
            if (child.nodeType === 3) {
              const text = keep ? child.data.replace(/\r\n?/g, "\n") : child.data.replace(/[\t\n\r ]+/g, " ");
              if (!text.trim() && !open) continue;
              if (!open) start("body", 0);
              open.runs.push({ t: text, ...look });
              continue;
            }
            if (child.nodeType !== 1 || /^(STYLE|SCRIPT|TITLE|META|LINK)$/.test(child.tagName)) continue;
            const tag = child.tagName, next = style(child, look), keeps = keep || tag === "PRE" || /pre/.test(child.style.whiteSpace);
            if (tag === "BR") { if (open) open.runs.push({ t: "\n", ...look }); continue; }
            if (tag === "TABLE") {
              open = null;
              const rows = [...child.rows].map(row => [...row.cells].map(cell => { const into = []; runs(cell, style(cell, {}), keeps, into); return trim(into); }));
              if (rows.length) out.push({ kind: "table", rows });
              continue;
            }
            if (!isBlock(tag)) { walk(child, next, list, depth, keeps); continue; }
            open = null;
            if (/^H[1-6]$/.test(tag)) start("heading", Number(tag[1]));
            else if (tag === "LI") start(list === "OL" ? "numbered" : "bullet", Math.max(0, depth - 1));
            walk(child, /^H[1-6]$/.test(tag) ? { ...next, b: false } : next, tag === "UL" || tag === "OL" ? tag : list, depth + (tag === "UL" || tag === "OL" ? 1 : 0), keeps);
            open = null;
          }
        }
        function trim(list) {
          while (list.length && !list[0].t.trim()) list.shift();
          while (list.length && !list[list.length - 1].t.trim()) list.pop();
          if (list.length) { list[0].t = list[0].t.trimStart(); list[list.length - 1].t = list[list.length - 1].t.trimEnd(); }
          return list;
        }
        walk(page.body, {}, null, 0, false);
        return out.map(block => block.runs ? { ...block, runs: trim(block.runs) } : block).filter(block => block.kind === "table" || block.runs.length);
      }
      document.addEventListener("paste", event => {
        event.preventDefault();
        if (!editable) return;
        const data = event.clipboardData;
        const html = data.getData("text/html"), text = data.getData("text/plain");
        const picture = [...data.files].find(file => file.type.startsWith("image/"));
        if (picture && !text) {
          const reader = new FileReader();
          reader.onload = () => {
            const data = String(reader.result).split(",")[1] ?? "";
            if (isDeck) deck.insertPicture(data); else act("image", { data });
          };
          reader.readAsDataURL(picture);
          return;
        }
        const blocks = html ? blocksFrom(html) : [];
        // 只有一段普通文字的，当纯文字接在光标处。
        const plain = blocks.length === 0 || (blocks.length === 1 && blocks[0].kind === "body" && blocks[0].runs.every(run => !run.b && !run.i && !run.u && !run.s && !run.a));
        if (plain && text) act("paste", { data: text }); else if (blocks.length) act("paste", { data: text, blocks });
      });
      for (const type of ["dragstart", "drop"]) root.addEventListener(type, event => event.preventDefault());

      root.addEventListener("click", event => {
        const atom = event.target.closest?.("[data-a]");
        if (atom && root.contains(atom)) {
          const range = document.createRange();
          range.selectNode(atom);
          window.getSelection().removeAllRanges();
          window.getSelection().addRange(range);
        }
        const link = event.target.closest?.(".link");
        if (link && (event.metaKey || !editable)) { event.preventDefault(); host.postMessage({ type: "open", link: link.title }); }
      });

      // iOS 点按以后，系统按词的边界放光标；在表格里它会越过格子，放到下一格的开头，或者表格前面那一段的末尾
      // （iOS 27.2 模拟器，不改网页也这样）。按手指的位置自己算好该在哪，点完半秒内它放到了别的段落就放回来。
      let tap = null;
      const isWord = character => /[\p{L}\p{N}]/u.test(character) && !/[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}]/u.test(character);
      function tapped(p, x, y) {
        const found = document.caretRangeFromPoint(x, y);
        const text = read(p);
        if (!found || !p.contains(found.startContainer)) return x > p.getBoundingClientRect().left + p.getBoundingClientRect().width / 2 ? text.length : 0;
        // 落在一个词中间的，挪到近的那一头，和系统平常的习惯一样。
        const at = offsetIn(p, found.startContainer, found.startOffset);
        let start = at, end = at;
        while (start > 0 && isWord(text[start - 1])) start -= 1;
        while (end < text.length && isWord(text[end])) end += 1;
        return start === at || end === at ? at : at - start < end - at ? start : end;
      }
      root.addEventListener("touchstart", event => {
        const touch = event.touches[0], p = paragraphOf(event.target);
        tap = event.touches.length === 1 && p ? { p, x: touch.clientX, y: touch.clientY, at: performance.now(), until: 0, tries: 0 } : null;
      }, { passive: true });
      root.addEventListener("touchmove", event => {
        const touch = event.touches[0];
        if (tap && Math.hypot(touch.clientX - tap.x, touch.clientY - tap.y) > 8) tap = null;
      }, { passive: true });
      root.addEventListener("touchend", () => {
        if (!tap || performance.now() - tap.at > 350) { tap = null; return; }
        tap.until = performance.now() + 500;
        tap.want = [key(tap.p), tapped(tap.p, tap.x, tap.y)];
      }, { passive: true });
      function keepTapped() {
        const selection = window.getSelection();
        if (!tap?.until || performance.now() > tap.until || tap.tries > 5 || !root.contains(tap.p) || !selection.rangeCount || !selection.isCollapsed) return;
        if (paragraphOf(selection.anchorNode) === tap.p) return;
        const point = pointAt(...tap.want);
        tap.tries += 1;
        if (point) selection.setBaseAndExtent(point[0], point[1], point[0], point[1]);
      }

      let reported = "", scheduled = false;
      function report() {
        if (scheduled || composing) return;
        scheduled = true;
        // 不用 requestAnimationFrame：窗口被挡住时它不来，工具栏和 AI 就不知道光标挪了。
        setTimeout(() => {
          scheduled = false;
          if (composing || busy) return;   // 换完、拼完会再来问一次
          const range = current();
          if (!range && !isDeck) return;
          if (dirty.size) tidy();
          // PPT 里还要说选中了哪个形状、在哪一页：没有光标时工具栏也得知道往哪加东西。
          const state = isDeck ? { ...range, ...deck.state(!!range) } : range;
          const text = JSON.stringify(state);
          if (text === reported) return;
          if (!before) { reported = text; pending = false; host.postMessage({ type: "select", ...state }); }
        }, 15);
      }
      document.addEventListener("selectionchange", () => { if (!composing) keepTapped(); deck?.moved(); report(); });

      function paint() {
        for (const name of ["read", "changed"]) {
          for (const node of root.querySelectorAll(`.ai-${name}`)) if (!marks[name].has(numberOf(node))) node.classList.remove(`ai-${name}`);
          for (const k of marks[name]) block(k)?.classList.add(`ai-${name}`);
        }
        for (const node of root.querySelectorAll(".ai-selected")) if (numberOf(node) !== marks.selected) node.classList.remove("ai-selected");
        if (marks.selected !== null) block(marks.selected)?.classList.add("ai-selected");
      }
      const numberOf = node => Number(node.dataset.k ?? node.dataset.x);
      const block = k => root.querySelector(`[data-k="${k}"], [data-x="${k}"]`);

      const deck = isDeck ? window.skyfolioDeck({ root, send, later, report, paragraphOf, hostOf, read, key, select, current, isEditable: () => editable }) : null;

      window.skyfolio = {
        apply: reply => later(() => apply(reply)),
        load(html, canEdit) {
          root.innerHTML = html;
          editable = canEdit;
          openHosts();
          before = null; dirty.clear(); pending = false; waiting.length = 0; busy = false;
          paint();
          deck?.applied();
        },
        setEditable(on) { editable = on; openHosts(); deck?.applied(); },
        mark(next) { marks = { read: new Set(next.read), changed: new Set(next.changed), selected: next.selected }; paint(); },
        show(k, at) { block(k)?.scrollIntoView({ block: at }); },
        focus() { if (isDeck) { report(); return; } root.focus(); if (!current() && root.querySelector("p[data-k]")) select([key(root.querySelector("p[data-k]")), 0], [key(root.querySelector("p[data-k]")), 0]); },
        command(name, extra) { act(name, extra ?? {}); },
        // 敲的字、排着队的回车都交到 App 手里、也有了回话，才算完。
        flush() { if (!composing) sync(); return !composing && !busy && !waiting.length && unanswered === 0; },
        position() {
          const range = current();
          let visible = isDeck ? deck.state(false).section : null;
          if (!isDeck) for (const node of root.querySelectorAll("main > [data-k]")) if (node.getBoundingClientRect().bottom > 0) { visible = Number(node.dataset.k); break; }
          return { visible, range, text: window.getSelection().toString().slice(0, 200) };
        },
      };
    })();
    """#
}
