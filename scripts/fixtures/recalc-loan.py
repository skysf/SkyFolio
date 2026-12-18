#!/usr/bin/env python3
"""Fixtures/loan.xlsx 公式缓存值的独立对照：不用 App 的公式引擎，另用 Python 算一遍。

为什么要它：自检 GoldenLoanChecks 拿文件里存的缓存值当答案，检查我们的引擎重算得对不对。
样例 2026-12-18 换成编造的数据以后，缓存值不再是腾讯文档算的，改由这个脚本算；答案和被测的引擎
必须是两套实现，否则对照就成了自己对自己。

只认这份样例用到的写法，碰到别的就报错退出，不猜、不悄悄算错：
- 公式：数字、单元格引用（可带 $）、SUM 里的区域、加减乘除、括号、正负号；函数只有 SUM 和
  RATE(期数, 每期付款, 现值)。
- 格子：不带命名空间前缀（<x:c> 这种报错）；属性要全认得出来，必须有 r；<f> 只能是普通公式
  （共享公式、数组公式都报错）；公式格只能是数字类型。
  算术里引用的格子只能是数字或空格子（空格子当 0）；SUM 的区域里跳过文字（Excel 也这样），
  布尔值、错误值、日期、内联文字参与算术一律报错。
- zip：条目从头紧挨着排、没有 data descriptor、没有 zip64、没有加密，压缩方式只有存储和 deflate，
  CRC 和大小要和头里写的一致。

  recalc-loan.py check Fixtures/loan.xlsx        重算，和文件里的缓存值比，对不上就退出 1
  recalc-loan.py write 输入.xlsx 输出.xlsx       重算，把缓存值写进新文件。只重写 sheet1.xml（按它原来的
                                                 压缩方式），别的 zip 条目、头和先后逐字节照抄；写完自己读回来
                                                 再核一遍；先写到同目录下独占的临时文件，读回来比对
                                                 无误才替换目标，出错不留半个文件

只用 Python 标准库。
"""
import io
import os
import re
import struct
import sys
import tempfile
import zipfile
import zlib
from decimal import Decimal, getcontext

getcontext().prec = 50

SHEET = "xl/worksheets/sheet1.xml"
CELL = re.compile(r"<c\b([^>]*?)(/>|>(.*?)</c>)", re.S)
ATTR = re.compile(r"""\s+([\w:.-]+)\s*=\s*(?:"([^"]*)"|'([^']*)')""")
# 格子里允许的写法：可选的普通公式，后面跟可选的缓存值（<v>…</v>、<v/>）或内联文字（<is>…</is>）
INNER = re.compile(r"(?:<f>([^<]*)</f>)?(?:<v>([^<]*)</v>|<v/>|(<is>.*?</is>))?", re.S)
KINDS = {"n", "s", "str", "inlineStr", "b", "e", "d"}
TEXT_KINDS = {"s", "str", "inlineStr"}
TOKEN = re.compile(r"\s*(?:([A-Z]+)\(|(\$?[A-Z]+\$?\d+(?::\$?[A-Z]+\$?\d+)?)|(\d+(?:\.\d+)?)|([-+*/(),]))")
MAX_COLUMN, MAX_ROW = 16384, 1048576


# ---------- zip：按原样读写，只换指定条目的内容 ----------

def zip64_extra(extra):
    """额外字段里有没有 zip64 的那一段（编号 1，里面存着真实大小，重写时没法跟着改）。"""
    pos = 0
    while pos < len(extra):
        if pos + 4 > len(extra):
            raise ValueError("zip 额外字段的长度不对")
        kind, size = struct.unpack("<HH", extra[pos:pos + 4])
        if kind == 1:
            return True
        pos += 4 + size
    if pos != len(extra):
        raise ValueError("zip 额外字段的长度不对")
    return False


def read_zip(data):
    """返回 ([(名字, 本地头字节, 压缩数据, 中央目录记录字节, 本地头位置)]（按中央目录的顺序）, 尾记录字节)。
    不是样例这种简单布局就报错，免得写出坏文件。"""
    end = data.rfind(b"PK\x05\x06")
    if end < 0 or len(data) - end < 22:
        raise ValueError("找不到 zip 的尾记录")
    disk, cd_disk, on_disk, count, cd_size, cd_offset, comment = struct.unpack("<HHHHIIH", data[end + 4:end + 22])
    if end + 22 + comment != len(data):
        raise ValueError("zip 尾记录的注释长度和文件对不上")
    if disk or cd_disk or on_disk != count:
        raise ValueError("不支持分卷的 zip")
    if count == 0xFFFF or 0xFFFFFFFF in (cd_size, cd_offset) or data[end - 20:end - 16] == b"PK\x06\x07":
        raise ValueError("不支持 zip64")
    if cd_offset + cd_size != end:
        raise ValueError("zip 的中央目录和尾记录之间有别的东西")
    entries, names, pos = [], set(), cd_offset
    for _ in range(count):
        if data[pos:pos + 4] != b"PK\x01\x02":
            raise ValueError("zip 中央目录记录坏了")
        (_, _, _, flag, method, _, _, crc, csize, usize, nlen, xlen, clen, _, _, _,
         offset) = struct.unpack("<IHHHHHHIIIHHHHHII", data[pos:pos + 46])
        central = data[pos:pos + 46 + nlen + xlen + clen]
        name = central[46:46 + nlen].decode("utf-8")
        if flag & 0x01:
            raise ValueError(f"{name}：不支持加密的条目")
        if flag & 0x08:
            raise ValueError(f"{name}：不支持带 data descriptor 的条目")
        if method not in (0, 8):
            raise ValueError(f"{name}：只支持存储和 deflate 两种压缩方式")
        if 0xFFFFFFFF in (csize, usize, offset) or zip64_extra(central[46 + nlen:46 + nlen + xlen]):
            raise ValueError(f"{name}：不支持 zip64")
        if name in names:
            raise ValueError(f"{name}：zip 里有重名条目")
        names.add(name)
        if data[offset:offset + 4] != b"PK\x03\x04":
            raise ValueError(f"{name}：本地头坏了")
        lflag, lmethod, _, _, lcrc, lcsize, lusize, lnlen, lxlen = struct.unpack("<HHHHIIIHH", data[offset + 6:offset + 30])
        header = data[offset:offset + 30 + lnlen + lxlen]
        if 0xFFFFFFFF in (lcsize, lusize) or zip64_extra(header[30 + lnlen:]):
            raise ValueError(f"{name}：不支持 zip64")
        if (lflag, lmethod, lcrc, lcsize, lusize) != (flag, method, crc, csize, usize) \
                or header[30:30 + lnlen] != central[46:46 + nlen]:
            raise ValueError(f"{name}：本地头和中央目录对不上")
        body = data[offset + len(header):offset + len(header) + csize]
        entries.append((name, header, body, central, offset))
        pos += len(central)
    if pos != end:
        raise ValueError("zip 的中央目录长度和记录对不上")
    # 本地条目要从文件开头紧挨着排到中央目录，中间没有别的字节，照抄时才不会丢东西
    expected = 0
    for _, header, body, _, offset in sorted(entries, key=lambda e: e[4]):
        if offset != expected:
            raise ValueError("zip 的本地条目之间有空隙或重叠")
        expected = offset + len(header) + len(body)
    if expected != cd_offset:
        raise ValueError("zip 的本地条目和中央目录之间有别的东西")
    return entries, data[end:]


def contents(entry):
    """条目解压后的内容；CRC 或大小和头里写的不一样就报错（文件坏了，不能拿来算）。"""
    name, header, body = entry[0], entry[1], entry[2]
    method = struct.unpack("<H", header[8:10])[0]
    crc, _, size = struct.unpack("<III", header[14:26])
    raw = body if method == 0 else zlib.decompress(body, -15)
    if zlib.crc32(raw) & 0xFFFFFFFF != crc or len(raw) != size:
        raise ValueError(f"{name}：CRC 或大小和头里写的对不上，文件坏了")
    return raw


def write_zip(entries, eocd, replace):
    """replace：名字 → 新内容。被换的条目按原来的压缩方式（存储或 deflate）重写，改 CRC、大小；
    其余逐字节照抄。本地条目按原来在文件里的先后写，中央目录按原来的顺序写。"""
    missing = set(replace) - {e[0] for e in entries}
    if missing:
        raise ValueError(f"zip 里没有 {sorted(missing)}")
    out, offsets, sizes = bytearray(), {}, {}
    for name, header, body, _, _ in sorted(entries, key=lambda e: e[4]):
        if name in replace:
            raw = replace[name]
            if struct.unpack("<H", header[8:10])[0] == 8:
                packer = zlib.compressobj(9, zlib.DEFLATED, -15)
                body = packer.compress(raw) + packer.flush()
            else:
                body = raw
            sizes[name] = struct.pack("<III", zlib.crc32(raw) & 0xFFFFFFFF, len(body), len(raw))
            header = bytearray(header)
            header[14:26] = sizes[name]
        offsets[name] = len(out)
        out += header + body
    cd_offset = len(out)
    for name, _, _, central, _ in entries:
        central = bytearray(central)
        if name in sizes:
            central[16:28] = sizes[name]
        central[42:46] = struct.pack("<I", offsets[name])
        out += central
    eocd = bytearray(eocd)
    eocd[12:20] = struct.pack("<II", len(out) - cd_offset, cd_offset)
    return bytes(out + eocd)


# ---------- 公式 ----------

def column_number(letters):
    n = 0
    for ch in letters:
        n = n * 26 + ord(ch) - 64
    return n


def column_letters(n):
    s = ""
    while n:
        n, r = divmod(n - 1, 26)
        s = chr(65 + r) + s
    return s


def split_ref(ref):
    """「$A$1」「A1」→ (列号, 行号)；超出 Excel 的范围（比如 A0）就报错。"""
    m = re.fullmatch(r"\$?([A-Z]{1,3})\$?(\d+)", ref)
    if not m:
        raise ValueError(f"认不出的单元格地址：{ref}")
    column, row = column_number(m.group(1)), int(m.group(2))
    if not (1 <= column <= MAX_COLUMN and 1 <= row <= MAX_ROW):
        raise ValueError(f"单元格地址超出范围：{ref}")
    return column, row


def canonical(ref):
    column, row = split_ref(ref)
    return f"{column_letters(column)}{row}"


def annuity(r, n):
    """Σ (1+r)^-k，k = 1..n。逐项累加，不用 (1-(1+r)^-n)/r：r 接近 0 时那个写法相减会丢精度；r = 0 时正好是 n。"""
    v = 1 / (1 + r)
    term, total = v, Decimal(0)
    for _ in range(n):
        total += term
        term *= v
    return total


def rate(nper, pmt, pv):
    """RATE(nper, pmt, pv)，fv=0、期末付款，求精确解。

    只接受贷款这种情形：期数是正整数，现值和每期付款一正一负。方程是 pv + pmt·Σ(1+r)^-k = 0，
    Σ 在 r > -1 上从 +∞ 严格降到 0，所以解唯一。先夹出一个两端异号的区间（往正的方向翻倍，
    往负的方向向 -1 逼近），再二分到相对宽度 1e-42；代回方程不成立就报错。
    不模仿 Excel 的迭代：Excel、腾讯文档的结果和精确解差在 1e-10 量级，golden 的 RATE 容差留着这档。"""
    n = int(nper)
    if n != nper or n < 1:
        raise ValueError(f"RATE：期数要是正整数，现在是 {nper}")
    if pv == 0 or pmt == 0 or (pv > 0) == (pmt > 0):
        raise ValueError(f"RATE：只支持现值和每期付款一正一负，现在是 pv={pv}、pmt={pmt}")
    direction = 1 if pmt < 0 else -1

    def rising(r):
        """方程左边乘上符号，变成随 r 递增的函数。"""
        return direction * (pv + pmt * annuity(r, n))

    at_zero = rising(Decimal(0))
    if at_zero == 0:
        return Decimal(0)
    if at_zero < 0:
        low, high = Decimal(0), Decimal(1)
        while rising(high) < 0:
            low, high = high, high * 2
            if high > 10 ** 9:
                raise ValueError("RATE：每期利率大得不合理，找不到解")
    else:
        low, high = Decimal("-0.5"), Decimal(0)
        while rising(low) > 0:
            low, high = -1 + (low + 1) / 2, low
            if low + 1 < Decimal("1e-30"):
                raise ValueError("RATE：每期利率太接近 -1，找不到解")
    for _ in range(5000):
        if high - low <= max(abs(low), abs(high)) * Decimal("1e-42"):
            break
        middle = (low + high) / 2
        value = rising(middle)
        if value == 0:
            low = high = middle
        elif value < 0:
            low = middle
        else:
            high = middle
    else:
        raise ValueError("RATE 二分没有收敛")
    r = (low + high) / 2
    residual = pv + pmt * annuity(r, n)
    if abs(residual) > abs(pv) * Decimal("1e-30"):
        raise ValueError(f"RATE：解 {r} 代回方程不成立（差 {residual}）")
    return r


def attributes(text):
    """开始标签里的属性 → 字典。整段都要认得出来（等号两边可以有空格，单双引号都行），认不全就报错，
    免得漏掉 t 这样的属性、把文字当成数字算。"""
    attrs, pos = {}, 0
    while True:
        m = ATTR.match(text, pos)
        if not m:
            break
        if m.group(1) in attrs:
            raise ValueError(f"属性 {m.group(1)} 出现了两次：{text}")
        attrs[m.group(1)] = m.group(2) if m.group(2) is not None else m.group(3)
        pos = m.end()
    if text[pos:].strip():
        raise ValueError(f"认不出的属性写法：{text}")
    return attrs


def parse_cell(m):
    """CELL 的一个匹配 → (地址, 公式, 缓存值, 类型)。不是样例里那几种写法就报错。
    内联文字的「缓存值」记成它的 XML 原文：不是空格子，算术里引用它会报错。"""
    attrs = attributes(m.group(1))
    if "r" not in attrs:
        raise ValueError(f"格子没有 r 属性：{m.group(0)[:80]}")
    address = attrs["r"]
    if canonical(address) != address:
        raise ValueError(f"格子的 r 属性不是标准写法：{address}")
    inner = m.group(3) or ""
    shape = INNER.fullmatch(inner)
    if not shape:
        raise ValueError(f"{address}：不支持的格子写法：{inner[:80]}")
    formula, value, inline = shape.groups()
    kind = attrs.get("t", "n")
    if kind not in KINDS:
        raise ValueError(f"{address}：不认识的格子类型 t=\"{kind}\"")
    if (inline is not None) != (kind == "inlineStr"):
        raise ValueError(f"{address}：<is> 只能用在 t=\"inlineStr\" 的格子里")
    if formula is not None and kind != "n":
        raise ValueError(f"{address}：公式格的类型是 t=\"{kind}\"，这里只算得了数字")
    value = inline if inline is not None else (value or None)
    if kind == "n" and value is not None:
        try:
            if not Decimal(value).is_finite():
                raise ValueError
        except (ArithmeticError, ValueError):
            raise ValueError(f"{address}：数字格的值不是数字：{value}") from None
    return address, formula.lstrip("=") if formula is not None else None, value, kind


class Sheet:
    _WORKING = object()

    def __init__(self, xml):
        self.cells = {}
        if re.search(r"</?[\w.-]+:(?:worksheet|sheetData|row|c|f|v|is)\b", xml):
            raise ValueError("不支持带命名空间前缀的写法（比如 <x:c>）")
        matches = list(CELL.finditer(xml))
        if len(matches) != len(re.findall(r"<c\b", xml)):
            raise ValueError("有 <c> 没认出来")
        for m in matches:
            address, formula, value, kind = parse_cell(m)
            if address in self.cells:
                raise ValueError(f"{address}：同一个格子出现了两次")
            self.cells[address] = (formula, value, kind)
        if len(re.findall(r"<f\b", xml)) != sum(1 for f, _, _ in self.cells.values() if f is not None):
            raise ValueError("有 <f> 不在认得出的格子里")
        self.memo = {}

    def value(self, address):
        """算术里用的值：数字，或空格子当 0。别的类型报错。"""
        if address in self.memo:
            if self.memo[address] is Sheet._WORKING:
                raise ValueError(f"{address}：循环引用")
            return self.memo[address]
        formula, cached, kind = self.cells.get(address, (None, None, "n"))
        if formula is not None:
            self.memo[address] = Sheet._WORKING
            result = Formula(formula, self).evaluate()
        elif cached is None:
            result = Decimal(0)
        elif kind == "n":
            result = Decimal(cached)
        else:
            raise ValueError(f"{address}：t=\"{kind}\" 的格子不能参与算术（Excel 会出错或另有规则，这里不猜）")
        self.memo[address] = result
        return result

    def range_values(self, ref):
        """SUM 里区域的值：跳过文字和空格子，和 Excel 一样；端点可以反着写。"""
        first, last = ref.split(":")
        (c1, r1), (c2, r2) = split_ref(first), split_ref(last)
        values = []
        for r in range(min(r1, r2), max(r1, r2) + 1):
            for c in range(min(c1, c2), max(c1, c2) + 1):
                address = f"{column_letters(c)}{r}"
                formula, cached, kind = self.cells.get(address, (None, None, "n"))
                if formula is None and (cached is None or kind in TEXT_KINDS):
                    continue
                values.append(self.value(address))
        return values


class Formula:
    def __init__(self, text, sheet):
        self.tokens, self.sheet, pos = [], sheet, 0
        text = text.strip()
        while pos < len(text):
            m = TOKEN.match(text, pos)
            if not m or m.end() == pos:
                raise ValueError(f"认不出的公式：{text}")
            self.tokens.append(m.groups())
            pos = m.end()
        self.at = 0
        self.text = text

    def peek(self):
        return self.tokens[self.at] if self.at < len(self.tokens) else (None, None, None, None)

    def take(self, op):
        if self.peek()[3] != op:
            raise ValueError(f"{self.text}：这里要 {op}")
        self.at += 1

    def evaluate(self):
        value = self.expression()
        if self.at != len(self.tokens):
            raise ValueError(f"{self.text}：后面有多余的东西")
        return value

    def expression(self):
        value = self.term()
        while self.peek()[3] in ("+", "-"):
            op = self.peek()[3]
            self.at += 1
            value = value + self.term() if op == "+" else value - self.term()
        return value

    def term(self):
        value = self.factor()
        while self.peek()[3] in ("*", "/"):
            op = self.peek()[3]
            self.at += 1
            value = value * self.factor() if op == "*" else value / self.factor()
        return value

    def factor(self):
        function, ref, number, op = self.peek()
        self.at += 1
        if op == "-":
            return -self.factor()
        if op == "+":
            return self.factor()
        if op == "(":
            value = self.expression()
            self.take(")")
            return value
        if number is not None:
            return Decimal(number)
        if ref is not None:
            if ":" in ref:
                raise ValueError(f"{self.text}：区域只能出现在 SUM 里")
            return self.sheet.value(canonical(ref))
        if function == "SUM":
            total = Decimal(0)
            while True:
                _, ref, _, _ = self.peek()
                if ref is not None and ":" in ref:
                    self.at += 1
                    total += sum(self.sheet.range_values(ref), Decimal(0))
                else:
                    total += self.expression()
                if self.peek()[3] == ",":
                    self.at += 1
                    continue
                self.take(")")
                return total
        if function == "RATE":
            args = [self.expression()]
            while self.peek()[3] == ",":
                self.at += 1
                args.append(self.expression())
            self.take(")")
            if len(args) != 3:
                raise ValueError(f"{self.text}：RATE 只支持三个参数")
            return rate(*args)
        raise ValueError(f"{self.text}：不认识 {function or ref or number or op}")


def cached_text(value):
    """本样例的写法：15 位有效数字，普通十进制（不用指数），去掉小数末尾的 0，负零写成 0。"""
    if value == 0:
        return "0"
    rounded = value.quantize(Decimal(1).scaleb(value.adjusted() - 14))
    text = format(rounded, "f")
    return text.rstrip("0").rstrip(".") if "." in text else text


def recalculated(xml):
    """返回 (新的 sheet XML, [(格子, 公式, 文件里的缓存值, 重算的值)])。"""
    sheet = Sheet(xml)
    rows = []

    def patch(m):
        address, formula, old, _ = parse_cell(m)
        if formula is None:
            return m.group(0)
        new = cached_text(sheet.value(address))
        rows.append((address, formula, old, new))
        # 格子里只有 <f>…</f>，后面可能跟着 <v>…</v> 或 <v/>，也可能什么都没有：整段换成 <f>…</f><v>新值</v>
        start, end = m.start(3) - m.start(0), m.end(3) - m.start(0)
        f_part = re.match(r"<f>[^<]*</f>", m.group(3)).group(0)
        return m.group(0)[:start] + f_part + f"<v>{new}</v>" + m.group(0)[end:]

    new_xml = CELL.sub(patch, xml)
    if len(rows) != sum(1 for f, _, _ in sheet.cells.values() if f is not None):
        raise ValueError("有公式没写回去")
    return new_xml, rows


def mismatches(rows):
    return [(a, f, old, new) for a, f, old, new in rows
            if old is None or abs(Decimal(old) - Decimal(new)) > abs(Decimal(new)) * Decimal("1e-14")]


def sheet_xml(entries):
    found = [e for e in entries if e[0] == SHEET]
    if not found:
        raise ValueError(f"zip 里没有 {SHEET}")
    return contents(found[0]).decode("utf-8")


def check(path):
    entries, _ = read_zip(open(path, "rb").read())
    _, rows = recalculated(sheet_xml(entries))
    bad = mismatches(rows)
    for a, f, old, new in bad:
        print(f"{a} ={f}：文件里 {old}，重算 {new}")
    print(f"{len(rows)} 个公式，{len(bad)} 个对不上")
    return 1 if bad else 0


def write(source, target):
    entries, eocd = read_zip(open(source, "rb").read())
    new_xml, rows = recalculated(sheet_xml(entries))
    out = write_zip(entries, eocd, {SHEET: new_xml.encode("utf-8")})
    # 写出去之前自己核一遍：标准库能完整读出来，别的条目内容一字不差，重算的缓存值全都对得上
    with zipfile.ZipFile(io.BytesIO(out)) as z:
        if z.testzip() is not None:
            raise ValueError(f"写出的 zip 坏了：{z.testzip()}")
        for entry in entries:
            if entry[0] != SHEET and z.read(entry[0]) != contents(entry):
                raise ValueError(f"写出的 {entry[0]} 和原来的不一样")
    again_entries, _ = read_zip(out)
    _, again = recalculated(sheet_xml(again_entries))
    if mismatches(again) or len(again) != len(rows):
        raise ValueError("写出的文件重算后对不上")
    directory = os.path.dirname(os.path.abspath(target))
    handle, temporary = tempfile.mkstemp(prefix=os.path.basename(target) + ".", suffix=".tmp", dir=directory)
    try:
        with os.fdopen(handle, "wb") as f:
            f.write(out)
            f.flush()
            os.fsync(f.fileno())
        with open(temporary, "rb") as f:
            if f.read() != out:
                raise ValueError("写到磁盘上的内容和算好的不一样")
        os.replace(temporary, target)
    finally:
        if os.path.exists(temporary):
            os.remove(temporary)
    print(f"重算了 {len(rows)} 个公式，写到 {target}，核对通过")
    return 0


def main(argv):
    try:
        if len(argv) == 3 and argv[1] == "check":
            return check(argv[2])
        if len(argv) == 4 and argv[1] == "write":
            return write(argv[2], argv[3])
    except (ValueError, ArithmeticError, UnicodeDecodeError, OSError, zlib.error, zipfile.BadZipFile) as error:
        print(f"出错：{error}", file=sys.stderr)
        return 1
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
