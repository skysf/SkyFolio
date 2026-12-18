#!/usr/bin/env python3
"""Fixtures/loan.xlsx 公式缓存值的独立对照：不用 App 的公式引擎，另用 Python 算一遍。

为什么要它：自检 GoldenLoanChecks 拿文件里存的缓存值当答案，检查我们的引擎重算得对不对。
样例 2026-12-18 换成编造的数据以后，缓存值不再是腾讯文档算的，改由这个脚本算；答案和被测的引擎
必须是两套实现，否则对照就成了自己对自己。

只认样例里用到的写法：数字、单元格引用（可带 $）、SUM 里的区域、加减乘除、括号、负号，
函数只有 SUM 和 RATE(期数, 每期付款, 现值)。碰到别的就报错，不猜。

  recalc-loan.py check Fixtures/loan.xlsx        重算，和文件里的缓存值比，对不上就退出 1
  recalc-loan.py write 输入.xlsx 输出.xlsx       重算，把缓存值写进新文件；只重压 sheet1.xml，
                                                 别的 zip 条目、头和顺序逐字节照抄

只用 Python 标准库。
"""
import re
import struct
import sys
import zlib
from decimal import Decimal, getcontext

getcontext().prec = 50

SHEET = "xl/worksheets/sheet1.xml"
CELL = re.compile(r'<c r="([A-Z]+\d+)"([^>]*?)(?:/>|>(.*?)</c>)', re.S)
TOKEN = re.compile(r"\s*(?:([A-Z]+)\(|(\$?[A-Z]+\$?\d+(?::\$?[A-Z]+\$?\d+)?)|(\d+(?:\.\d+)?)|([-+*/(),]))")


# ---------- zip：按原样读写，只换指定条目的内容 ----------

def read_zip(data):
    """返回 [(名字, 本地头字节, 压缩数据, 中央目录记录字节)]，按文件里的顺序。"""
    end = data.rfind(b"PK\x05\x06")
    count, cd_size, cd_offset = struct.unpack("<HII", data[end + 10:end + 20])
    entries, pos = [], cd_offset
    for _ in range(count):
        (_, _, _, flag, method, _, _, crc, csize, usize, nlen, xlen, clen, _, _, _,
         offset) = struct.unpack("<IHHHHHHIIIHHHHHII", data[pos:pos + 46])
        if flag & 0x08:
            raise SystemExit("不支持带 data descriptor 的条目")
        central = data[pos:pos + 46 + nlen + xlen + clen]
        name = central[46:46 + nlen].decode("utf-8")
        lnlen, lxlen = struct.unpack("<HH", data[offset + 26:offset + 30])
        header = data[offset:offset + 30 + lnlen + lxlen]
        body = data[offset + len(header):offset + len(header) + csize]
        entries.append((name, header, body, central))
        pos += len(central)
    return entries, data[end:]


def contents(entry):
    _, header, body, _ = entry
    method = struct.unpack("<H", header[8:10])[0]
    return body if method == 0 else zlib.decompress(body, -15)


def write_zip(entries, eocd, replace):
    """replace：名字 → 新内容。被换的条目用 deflate 重压，改 CRC、大小；其余照抄。"""
    out, centrals = bytearray(), []
    for name, header, body, central in entries:
        header, central = bytearray(header), bytearray(central)
        if name in replace:
            raw = replace[name]
            packer = zlib.compressobj(9, zlib.DEFLATED, -15)
            body = packer.compress(raw) + packer.flush()
            sizes = struct.pack("<III", zlib.crc32(raw) & 0xFFFFFFFF, len(body), len(raw))
            header[14:26] = sizes
            central[16:28] = sizes
        central[42:46] = struct.pack("<I", len(out))
        out += header + body
        centrals.append(bytes(central))
    cd_offset = len(out)
    for central in centrals:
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


def split_ref(ref):
    m = re.fullmatch(r"\$?([A-Z]+)\$?(\d+)", ref)
    return column_number(m.group(1)), int(m.group(2))


def column_letters(n):
    s = ""
    while n:
        n, r = divmod(n - 1, 26)
        s = chr(65 + r) + s
    return s


def rate(nper, pmt, pv):
    """RATE(nper, pmt, pv)，fv=0、期末付款。牛顿法，从 0.1 开始（Excel 的默认猜测），算到 1e-40。"""
    n, r = int(nper), Decimal("0.1")
    if n != nper:
        raise ValueError("期数不是整数")
    for _ in range(500):
        a = (1 + r) ** n
        f = pv * a + pmt * (a - 1) / r
        da = n * (1 + r) ** (n - 1)
        df = pv * da + pmt * (da * r - (a - 1)) / (r * r)
        step = f / df
        r -= step
        if abs(step) < Decimal("1e-40"):
            return r
    raise ValueError("RATE 不收敛")


class Sheet:
    def __init__(self, xml):
        self.cells = {}
        for m in CELL.finditer(xml):
            address, attrs, inner = m.groups()
            if not inner:
                continue
            formula = re.search(r"<f[^>]*>([^<]*)</f>", inner)
            value = re.search(r"<v>([^<]*)</v>", inner)
            kind = re.search(r'\bt="(\w+)"', attrs)
            self.cells[address] = (formula.group(1).lstrip("=") if formula else None,
                                   value.group(1) if value else None, kind.group(1) if kind else None)
        self.memo = {}

    def value(self, address):
        if address in self.memo:
            return self.memo[address]
        formula, cached, kind = self.cells.get(address, (None, None, None))
        if formula is not None:
            result = Formula(formula, self).evaluate()
        elif cached is None or kind is not None:
            result = Decimal(0)          # 空格子、文字：算术里当 0（样例只在 SUM 区域里碰到空格子）
        else:
            result = Decimal(cached)
        self.memo[address] = result
        return result

    def range_values(self, ref):
        first, last = ref.split(":")
        (c1, r1), (c2, r2) = split_ref(first), split_ref(last)
        return [self.value(f"{column_letters(c)}{r}") for r in range(r1, r2 + 1) for c in range(c1, c2 + 1)]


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
            return self.sheet.value(ref.replace("$", ""))
        if function == "SUM":
            total = Decimal(0)
            while True:
                _, ref, _, _ = self.peek()
                if ref is not None and ":" in ref:
                    self.at += 1
                    total += sum(self.sheet.range_values(ref.replace("$", "")), Decimal(0))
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
    """和腾讯文档、Excel 一样存 15 位有效数字，去掉末尾的 0。"""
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
        address, _, inner = m.groups()
        formula = sheet.cells.get(address, (None,))[0]
        if formula is None:
            return m.group(0)
        old = sheet.cells[address][1]
        new = cached_text(sheet.value(address))
        rows.append((address, formula, old, new))
        return m.group(0).replace(f"<v>{old}</v>", f"<v>{new}</v>", 1)

    return CELL.sub(patch, xml), rows


def main(argv):
    if len(argv) == 3 and argv[1] == "check":
        entries, _ = read_zip(open(argv[2], "rb").read())
        xml = contents(next(e for e in entries if e[0] == SHEET)).decode("utf-8")
        _, rows = recalculated(xml)
        bad = [(a, f, old, new) for a, f, old, new in rows
               if old is None or abs(Decimal(old) - Decimal(new)) > abs(Decimal(new)) * Decimal("1e-14")]
        for a, f, old, new in bad:
            print(f"{a} ={f}：文件里 {old}，重算 {new}")
        print(f"{len(rows)} 个公式，{len(bad)} 个对不上")
        return 1 if bad else 0
    if len(argv) == 4 and argv[1] == "write":
        data = open(argv[2], "rb").read()
        entries, eocd = read_zip(data)
        xml = contents(next(e for e in entries if e[0] == SHEET)).decode("utf-8")
        new_xml, rows = recalculated(xml)
        open(argv[3], "wb").write(write_zip(entries, eocd, {SHEET: new_xml.encode("utf-8")}))
        print(f"重算了 {len(rows)} 个公式，写到 {argv[3]}")
        return 0
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
