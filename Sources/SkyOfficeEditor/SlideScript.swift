/// PPT 编辑页多出来的脚本：整页缩放、选中形状、拖动和改大小、空占位符的提示。改字的那一半和 Word 共用（EditorScript）。
///
/// 和改字一样，网页只负责手上的动作：拖的时候先把画面挪过去看，松手才告诉 App 新的位置，由它改文件、发回重画的那一块。
enum SlideScript {
    static let source = #"""
    window.skyfolioDeck = ({ root, send, later, report, hostOf, read, select, key: numberOf, current, isEditable }) => {
      const POINT = 0.75;          // 一个 CSS 像素是多少磅
      let picked = null;           // 选中的形状（最外层的）
      let drag = null;
      let scale = 0;

      const elementOf = node => (node?.nodeType === 1 ? node : node?.parentElement) ?? null;
      const shape = k => k === null ? null : root.querySelector(`.shapes > .shape[data-x="${k}"]`);
      const topShape = node => elementOf(node)?.closest(".shapes > .shape") ?? null;
      const sectionOf = node => elementOf(node)?.closest("section.card") ?? null;
      const number = value => Number.parseFloat(value) || 0;
      const anchor = () => window.getSelection().rangeCount ? window.getSelection().anchorNode : null;

      // 一页按窗口的宽缩放：里面的坐标一直是磅，存的时候不用换算。
      function fit() {
        const deck = root.querySelector(".deck");
        if (!deck) return;
        const wide = number(deck.style.getPropertyValue("--w")) / POINT, tall = number(deck.style.getPropertyValue("--h")) / POINT;
        const isSmall = root.clientWidth < 600, across = (root.clientWidth - (isSmall ? 16 : 56)) / wide;
        // 大屏幕上一页要整个看得见；窗口太矮也别缩得看不清字。
        const next = Math.min(1.5, Math.max(0.05, isSmall ? across : Math.min(across, Math.max((window.innerHeight - 64) / tall, across * 0.55))));
        if (Math.abs(next - scale) < 0.001) return;
        scale = next;
        root.style.setProperty("--s", String(scale));
        root.style.setProperty("--back", String(1 / scale));
      }
      new ResizeObserver(fit).observe(root);
      window.addEventListener("resize", fit);

      // 选中的框：四条边能拖着挪，八个点改大小。
      const grip = document.createElement("div");
      grip.className = "grip";
      for (const side of ["n", "e", "s", "w"]) { const edge = document.createElement("i"); edge.className = side; grip.append(edge); }
      for (const at of ["nw", "n", "ne", "e", "se", "s", "sw", "w"]) { const dot = document.createElement("b"); dot.dataset.at = at; grip.append(dot); }

      // 框着的是选中的形状；正在里面打字的那个也框出来，好拖它的边。
      const framed = () => shape(picked) ?? topShape(hostOf(anchor()));
      function outline() {
        const target = isEditable() ? framed() : null;
        if (!target || target.hidden) { grip.remove(); return; }
        const stage = target.closest(".stage");
        if (grip.parentElement !== stage) stage.append(grip);
        for (const name of ["left", "top", "width", "height", "transform"]) grip.style[name] = target.style[name];
        // 图片这些整个都能拖；有字的只能拖边，里面留给光标。
        grip.classList.toggle("solid", picked !== null && !target.querySelector("[data-edit]"));
        grip.classList.toggle("picked", picked !== null);
      }
      function leaveText() { window.getSelection().removeAllRanges(); document.activeElement?.blur?.(); }
      function pick(k) {
        const next = shape(k) ? k : null;
        if (next !== null) leaveText();
        picked = next;
        outline();
        report();
      }

      function hints(only) {
        for (const box of only ? [only] : root.querySelectorAll("[data-hint]")) box.classList.toggle("blank", [...box.querySelectorAll("p[data-k]")].every(p => !read(p)));
      }

      // 用户在哪一页：光标、选中的形状在的那一页；它滚出去了，就是看得见最多的那一页。
      const isVisible = node => { const box = node.getBoundingClientRect(); return box.bottom > 40 && box.top < window.innerHeight - 40; };
      function section(hasCaret) {
        const own = sectionOf(shape(picked)) ?? (hasCaret ? sectionOf(anchor()) : null);
        if (own && isVisible(own)) return Number(own.dataset.x);
        let best = own, most = 0;
        for (const card of root.querySelectorAll("section.card")) {
          const box = card.getBoundingClientRect(), seen = Math.min(box.bottom, window.innerHeight) - Math.max(box.top, 0);
          if (seen > most) { most = seen; best = card; }
          if (box.top > window.innerHeight) break;
        }
        return best ? Number(best.dataset.x) : null;
      }
      let settling = 0;
      window.addEventListener("scroll", () => { clearTimeout(settling); settling = setTimeout(report, 120); }, { passive: true });

      const place = target => ({ x: number(target.style.left), y: number(target.style.top), width: number(target.style.width), height: number(target.style.height) });
      const angle = target => number(/rotate\(([-\d.]+)deg\)/.exec(target.style.transform)?.[1]) * Math.PI / 180;
      function show(target, next) {
        for (const node of [target, grip]) for (const [name, value] of [["left", next.x], ["top", next.y], ["width", next.width], ["height", next.height]]) node.style[name] = value + "pt";
      }
      function moved(event) {
        const dx = (event.clientX - drag.clientX) / scale * POINT, dy = (event.clientY - drag.clientY) / scale * POINT;
        const { x, y, width, height } = drag.from;
        if (!drag.at) return { x: x + dx, y: y + dy, width, height };
        // 转过角度的：按它自己的方向拉，对面那条边不动。
        const cos = Math.cos(drag.angle), sin = Math.sin(drag.angle);
        const across = dx * cos + dy * sin, down = dy * cos - dx * sin;
        const sx = drag.at.includes("e") ? 1 : drag.at.includes("w") ? -1 : 0, sy = drag.at.includes("s") ? 1 : drag.at.includes("n") ? -1 : 0;
        let wide = Math.max(6, width + sx * across), tall = Math.max(6, height + sy * down);
        if (sx && sy && (drag.keepsShape || event.shiftKey) && width > 0 && height > 0) {
          const ratio = Math.max(wide / width, tall / height);
          wide = width * ratio; tall = height * ratio;
        }
        const ox = sx * (wide - width) / 2, oy = sy * (tall - height) / 2;
        return { x: x + width / 2 + ox * cos - oy * sin - wide / 2, y: y + height / 2 + ox * sin + oy * cos - tall / 2, width: wide, height: tall };
      }
      function begin(event, target, at) {
        drag = { target, at, clientX: event.clientX, clientY: event.clientY, from: place(target), angle: angle(target), keepsShape: target.classList.contains("picture"), id: event.pointerId, isMoving: false };
        try { root.setPointerCapture(event.pointerId); } catch {}
      }
      function commit(target, next) {
        const round = value => Math.round(value * 100) / 100;
        later(() => send({ type: "act", action: "place", object: Number(target.dataset.x), x: round(next.x), y: round(next.y), width: round(next.width), height: round(next.height) }));
      }

      root.addEventListener("pointerdown", event => {
        if (!isEditable() || event.button !== 0 || !event.isPrimary) return;
        if (event.target.closest(".grip")) {
          const target = framed();
          if (!target) return;
          event.preventDefault();
          if (picked === null) pick(Number(target.dataset.x));
          begin(event, target, event.target.dataset.at ?? null);
          return;
        }
        if (hostOf(event.target)) { if (picked !== null) { picked = null; outline(); report(); } return; }
        if (event.target.closest("button")) return;
        const target = topShape(event.target);
        if (!target) { leaveText(); pick(null); return; }
        if (event.pointerType === "mouse") event.preventDefault();
        pick(Number(target.dataset.x));
        // 手指第一下是选中，还能接着滚动页面；选中以后框子盖在上面，再拖才是挪。
        if (event.pointerType === "mouse") begin(event, target, null);
      });
      root.addEventListener("pointermove", event => {
        if (!drag || event.pointerId !== drag.id) return;
        if (!drag.isMoving && Math.hypot(event.clientX - drag.clientX, event.clientY - drag.clientY) < 3) return;
        drag.isMoving = true;
        show(drag.target, moved(event));
      });
      function finish(event, isCancelled) {
        if (!drag || event.pointerId !== drag.id) return;
        const { target, from, isMoving } = drag, next = isMoving ? moved(event) : from;
        drag = null;
        if (!isMoving) return;
        if (isCancelled) show(target, from); else commit(target, next);
      }
      root.addEventListener("pointerup", event => finish(event, false));
      root.addEventListener("pointercancel", event => finish(event, true));
      root.addEventListener("click", event => {
        const button = event.target.closest("button[data-act]");
        if (button && isEditable()) later(() => send({ type: "act", action: button.dataset.act, section: Number(sectionOf(button).dataset.x) }));
      });

      return {
        pick,
        applied() {
          fit();
          hints();
          if (picked !== null && !shape(picked)) picked = null;
          outline();
          report();
        },
        // 打出第一个字，提示马上让开。
        typed(node, starts = false) {
          const host = hostOf(node);
          if (host?.dataset.hint === undefined) return;
          if (starts) host.classList.remove("blank"); else hints(host);
        },
        moved() {
          if (picked !== null && current()) picked = null;
          if (!drag) outline();
        },
        state: hasCaret => ({ object: picked, section: section(hasCaret) }),
        insertPicture(data) {
          const at = section(!!current());
          if (at !== null) later(() => send({ type: "act", action: "picture", section: at, data }));
        },
        // 选中形状时的按键。返回真是处理掉了。
        key(event, command) {
          if (event.key === "Escape") {
            const target = framed();
            if (picked !== null) pick(null); else if (target) pick(Number(target.dataset.x));
            return target !== null;
          }
          const target = shape(picked);
          if (!target || command) return false;
          if (event.key === "Backspace" || event.key === "Delete") { later(() => send({ type: "act", action: "remove", object: Number(target.dataset.x) })); return true; }
          if (event.key === "Enter") {
            const p = target.querySelector("p[data-k]");
            if (!p) return true;
            picked = null;
            select([numberOf(p), 0], [numberOf(p), read(p).length]);
            return true;
          }
          const step = event.shiftKey ? 10 : 1, by = { ArrowLeft: [-step, 0], ArrowRight: [step, 0], ArrowUp: [0, -step], ArrowDown: [0, step] }[event.key];
          if (!by) return false;
          const now = place(target), next = { ...now, x: now.x + by[0], y: now.y + by[1] };
          show(target, next);
          commit(target, next);
          return true;
        },
      };
    };
    """#
}
