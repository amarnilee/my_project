#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
packet_gui.py  --  send_packet statement generator for manchester_packet_gen.v

  python packet_gui.py [AI-instruction.xlsx] [manchester_packet_gen.v]
  python packet_gui.py --check [AI-instruction.xlsx]      # 只列出 Excel 解析結果，不開視窗

需求: Python 2.7 或 3.x + tkinter   (openpyxl 可有可無: 沒安裝時自動改用內建的 xlsx 讀取器)
      Python 2 的視窗模組叫 Tkinter: RHEL/CentOS 7 請裝 `sudo yum install tkinter`；Python 3 則是 python3-tk / python3-tkinter

使用者只填: COM_CODE / Address / Idle bits / (需要時) payload
工具自動從 Excel 查出: CMD、PSI(=n_pay)、pay0(Sub-CMD)，並產生 send_packet / send_packet_nopay 敘述，
寫進 manchester_packet_gen.v 的 PACKET_GUI_BEGIN ~ PACKET_GUI_END 區塊。

COM_CODE 規則 (大小寫、空白/底線不拘):
  * Excel 同時有 READ/SET/BURN 的指令，要加前綴:  READ_WAFER_ID / SET_WAFER_ID / BURN_WAFER_ID
        READ -> Excel G,H,I 欄 (CMD=41)      SET -> M,N,O 欄 (CMD=42)      BURN -> S,T,U 欄 (CMD=43)
  * 只有 READ 的指令 (如 ANALOG_STATUS) 或特殊指令 (如 INIT、TEST_MODE) 直接寫名稱
  * PSI 取自 H(READ) / N(SET) / T(BURN) 欄；PSI == n_pay；PSI=0 自動改用 send_packet_nopay
  * 有 Sub-CMD 的指令: pay0 = Sub-CMD (自動)，使用者填 pay1.. ；沒有 Sub-CMD 的特殊指令: 使用者填 pay0..
Linux: 需有 python3-tk 與可用的 X11 顯示 (DISPLAY)；Verilog 檔的換行 (LF/CRLF) 會原樣保留，檔案需為 UTF-8。
數字輸入: 'h10 / 8'h1F / 0x10 / 10'b00_0001_0000 皆可；未加前綴一律視為 16 進位。Idle bits 為 10 進位。
"""
from __future__ import print_function, unicode_literals

import math
import io, os, re, sys, json, shutil
from collections import OrderedDict, namedtuple

PY2 = sys.version_info[0] == 2
text_type = unicode if PY2 else str          # noqa: F821  (unicode 只在 Python 2 存在)


def _to_text(v):
    if isinstance(v, text_type):
        return v
    if isinstance(v, bytes):
        return v.decode('utf-8', 'replace')
    return text_type(v)


def _msg(e):
    """例外訊息轉成文字 (Python 2 的 str(e) 遇到中文會出錯)"""
    try:
        return text_type(e)
    except UnicodeError:
        return _to_text(str(e))


def _fullmatch(pattern, s):                  # re.fullmatch 在 Python 2 不存在
    return re.match('(?:%s)\\Z' % pattern, s)


def _out(text, stream=None):
    stream = stream or sys.stdout
    stream.write(text.encode('utf-8') + b'\n' if PY2 else text + '\n')


def _die(text):
    _out(text, sys.stderr)
    sys.exit(1)


KIND_COLS = OrderedDict([('READ', (7, 8, 9)), ('SET', (13, 14, 15)), ('BURN', (19, 20, 21))])
UP_COLS = {'READ': (10, 11), 'SET': (16, 17)}   # Upstream (DUT 反饋) 的 CMD / Payload 欄: 有值 = 這個指令會有反饋
CODE_CHARS = 32                      # CMD_CODE 字串寬度 (字元數)，工具會把 Verilog task 的宣告放寬到這個值
BEGIN_MARK = '// >>> PACKET_GUI_BEGIN'
END_MARK = '// <<< PACKET_GUI_END'
ITEM_TAG = '// GUI_ITEM '

Spec = namedtuple(str('Spec'), str('row kind cmd psi sub sub_text fb'))   # fb = 反饋封包的 payload 數 Pn，None = 沒有反饋
Resolved = namedtuple(str('Resolved'), str('key base kind specs category'))


class ResolveError(Exception):
    pass


# ----------------------------------------------------------------------------
# Excel -> command table
# ----------------------------------------------------------------------------
def norm(name):
    return re.sub(r'\s+', '_', _to_text(name).strip()).upper()


def _hex_cell(v):
    if v is None or isinstance(v, bool):
        return None
    if isinstance(v, float) and v.is_integer():
        v = int(v)
    s = _to_text(v).strip()
    return int(s, 16) if _fullmatch(r'[0-9A-Fa-f]{1,2}', s) else None


def _int_cell(v):
    if v is None or isinstance(v, bool):
        return None
    try:
        return int(float(_to_text(v).strip()))
    except ValueError:
        return None


def _category(kinds):
    cmds = {s.cmd for lst in kinds.values() for s in lst}
    if any(c not in (0x41, 0x42, 0x43) for c in cmds):
        return 'SPECIAL'
    if 'READ' in kinds and 'SET' in kinds:
        return 'READ/SET'
    if 'READ' in kinds:
        return 'READ-only'
    return 'OTHER'



class _Cell(object):
    __slots__ = ('value',)

    def __init__(self, v):
        self.value = v


class _MiniSheet(object):
    """只用 Python 標準函式庫讀 xlsx 第一個工作表 (沒有安裝 openpyxl 時使用)。
    介面與 openpyxl 的 worksheet 相同: .max_row 與 .cell(row, col).value ；公式儲存格取快取值。"""

    def __init__(self, path):
        import zipfile
        import xml.etree.ElementTree as ET
        M = '{http://schemas.openxmlformats.org/spreadsheetml/2006/main}'
        R = '{http://schemas.openxmlformats.org/officeDocument/2006/relationships}'
        P = '{http://schemas.openxmlformats.org/package/2006/relationships}'
        z = zipfile.ZipFile(path)
        wb = ET.fromstring(z.read('xl/workbook.xml'))
        rid = wb.find(M + 'sheets').find(M + 'sheet').get(R + 'id')
        rels = ET.fromstring(z.read('xl/_rels/workbook.xml.rels'))
        target = [x.get('Target') for x in rels.findall(P + 'Relationship') if x.get('Id') == rid][0].lstrip('/')
        sheet_path = target if target.startswith('xl/') else 'xl/' + target
        shared = []
        if 'xl/sharedStrings.xml' in z.namelist():
            for si in ET.fromstring(z.read('xl/sharedStrings.xml')).findall(M + 'si'):
                parts = []
                for ch in si:                                   # 略過注音 (rPh)
                    if ch.tag == M + 't':
                        parts.append(ch.text or '')
                    elif ch.tag == M + 'r':
                        parts += [t.text or '' for t in ch.findall(M + 't')]
                shared.append(''.join(parts))
        self.cells, self.max_row = {}, 0
        for c in ET.fromstring(z.read(sheet_path)).iter(M + 'c'):
            m = re.match(r'([A-Z]+)(\d+)$', c.get('r'))
            col = 0
            for ch in m.group(1):
                col = col * 26 + ord(ch) - 64
            row = int(m.group(2))
            t, v = c.get('t'), c.find(M + 'v')
            if t == 'inlineStr':
                val = ''.join(x.text or '' for x in c.find(M + 'is').iter(M + 't'))
            elif v is None or v.text is None:
                continue
            elif t == 's':
                val = shared[int(v.text)]
            elif t in ('str', 'e'):
                val = v.text
            elif t == 'b':
                val = bool(int(v.text))
            else:
                f = float(v.text)
                val = int(f) if f.is_integer() else f
            self.cells[(row, col)] = val
            self.max_row = max(self.max_row, row)

    def cell(self, r, c):
        return _Cell(self.cells.get((r, c)))


def load_table(path):
    try:
        import openpyxl
        ws = openpyxl.load_workbook(path, data_only=True).worksheets[0]
    except ImportError:          # 沒裝 openpyxl: 改用內建讀取器，不需要 pip
        ws = _MiniSheet(path)
    table = OrderedDict()
    cur = None
    for r in range(3, ws.max_row + 1):
        a = ws.cell(r, 1).value
        if a is not None and _to_text(a).strip():
            if '[CONTINUE]' in _to_text(a).upper():      # 純註記列 (PROTECTION_KEY [CONTINUE])，沒有指令資料
                cur = None
                continue
            cur = norm(a)
            table.setdefault(cur, {'row': r, 'kinds': OrderedDict(), 'category': ''})
        if cur is None:
            continue
        for kind, (cc, pc, sc) in KIND_COLS.items():
            cmd = _hex_cell(ws.cell(r, cc).value)
            psi = _int_cell(ws.cell(r, pc).value)
            if cmd is None or psi is None:
                continue
            raw = ws.cell(r, sc).value
            sub = _hex_cell(raw)
            sub_text = None if raw is None else _to_text(raw).strip()
            if cmd in (0x41, 0x42, 0x43) and sub is None:
                continue                              # 續行列但沒有 Sub-CMD，不是獨立指令
            fb = None
            if kind in UP_COLS:
                ucmd = _hex_cell(ws.cell(r, UP_COLS[kind][0]).value)
                upsi = _int_cell(ws.cell(r, UP_COLS[kind][1]).value)
                if ucmd is not None and upsi is not None:
                    fb = upsi
            table[cur]['kinds'].setdefault(kind, []).append(Spec(r, kind, cmd, psi, sub, sub_text, fb))
    for k in [k for k, v in table.items() if not v['kinds']]:
        del table[k]
    for v in table.values():
        v['category'] = _category(v['kinds'])
    return table


def code_list(table):
    """GUI 自動完成清單"""
    out = []
    for name, v in table.items():
        if len(v['kinds']) == 1:
            out.append(name)
        else:
            out += [k + '_' + name for k in v['kinds']]
    return out


def resolve(table, code):
    key = norm(code)
    if not key:
        raise ResolveError('請輸入 COM_CODE')
    if key in table:
        kinds = table[key]['kinds']
        if len(kinds) == 1:
            k = next(iter(kinds))
            return Resolved(key, key, k, kinds[k], table[key]['category'])
        raise ResolveError("'%s' 同時有 %s 指令，請加前綴，例如 %s" %
                           (key, '/'.join(kinds), ' 或 '.join(k + '_' + key for k in kinds)))
    for k in KIND_COLS:
        if key.startswith(k + '_'):
            base = key[len(k) + 1:]
            if base in table:
                if k in table[base]['kinds']:
                    return Resolved(key, base, k, table[base]['kinds'][k], table[base]['category'])
                raise ResolveError("'%s' 在 Excel 裡沒有 %s 指令" % (base, k))
    raise ResolveError("找不到 COM_CODE '%s'" % key)


def user_count(spec):
    return max(spec.psi - (1 if spec.sub is not None else 0), 0)


def payload_labels(spec):
    first = 1 if spec.sub is not None else 0
    labels = []
    for i in range(user_count(spec)):
        lab = 'pay%d' % (first + i)
        if spec.sub is None and i == 0 and spec.sub_text and spec.sub_text not in ('-',):
            lab += ' (%s)' % spec.sub_text
        labels.append(lab)
    return labels


def describe(r):
    lines = []
    for s in r.specs:
        sub = 'pay0=0x%02X(Sub-CMD)' % s.sub if s.sub is not None else '無 Sub-CMD'
        mode = 'send_packet_nopay' if s.psi == 0 else 'send_packet'
        lines.append('%s  CMD=0x%02X  PSI=%d(n_pay=%d)  %s  -> %s   [Excel 第 %d 列]' %
                     (r.kind, s.cmd, s.psi, s.psi, sub, mode, s.row))
    lines.append('分類: %s    使用者需填 payload: %s' % (
        r.category, ', '.join(payload_labels(r.specs[0])) or '無'))
    return '\n'.join(lines)


# ----------------------------------------------------------------------------
# items -> Verilog statements
# ----------------------------------------------------------------------------
def parse_num(s):
    t = _to_text(s).strip().replace('_', '')
    if not t:
        raise ValueError('空白')
    m = _fullmatch(r"(\d+)?'([hHbBdDoO])([0-9a-fA-F]+)", t)
    if m:
        return int(m.group(3), {'h': 16, 'b': 2, 'd': 10, 'o': 8}[m.group(2).lower()])
    if _fullmatch(r'0[xX][0-9a-fA-F]+', t):
        return int(t, 16)
    if _fullmatch(r'0[bB][01]+', t):
        return int(t[2:], 2)
    if _fullmatch(r'[hH][0-9a-fA-F]+', t):
        return int(t[1:], 16)
    if _fullmatch(r'[0-9a-fA-F]+', t):
        return int(t, 16)
    raise ValueError("無法解讀數字 '%s'" % s)


def expand_item(table, item):
    r = resolve(table, item['code'])
    counts = {user_count(s) for s in r.specs}
    if len(counts) != 1:
        raise ResolveError('Excel 資料不一致: 同一指令各列需要的 payload 數量不同')
    need = counts.pop()
    user = list(item.get('pay', []))
    if len(user) != need:
        raise ResolveError('%s 需要 %d 個 payload (%s)，目前 %d 個' %
                           (r.key, need, ', '.join(payload_labels(r.specs[0])) or '無', len(user)))
    if not 0 <= item['addr'] <= 1023:
        raise ResolveError('Address 超出範圍 0..0x3FF')
    if item['idle'] < 0:
        raise ResolveError('Idle bits 不可為負')
    if any(not 0 <= v <= 255 for v in user):
        raise ResolveError('payload 必須是 0..0xFF')
    if len(r.key) > CODE_CHARS:
        raise ResolveError('COM_CODE 超過 %d 個字元' % CODE_CHARS)
    pkts = []
    for i, s in enumerate(r.specs):
        if s.cmd > 0x7F or s.psi > 7:
            raise ResolveError('Excel 的 CMD/PSI 超出欄位寬度 (CMD 7 bit, PSI 3 bit)')
        pays = ([s.sub] if s.sub is not None else []) + user
        pkts.append(dict(code=r.key, kind=r.kind, spec=s, idx=i + 1, total=len(r.specs),
                         addr=item['addr'], idle=item['idle'], pays=pays))
    return r, pkts


# ── Idle bits 自動計算 (Idle 欄位填 0 才啟動；填其他數字就照填) ─────────────────────
# 1 idle bit = 16 x 26.04 ns。公式的單位是 us，x 1000 換成 ns，除以 1 bit 的時間，無條件進位，再 +1 (clock variance 餘裕)
#   INIT       : (25.42*N + 13.33) us
#   READ (0x41、PING、IDENTIFY、OTP_DATA) : (16.67*Nth + 3.33*Pn + 19.17) us
#                Nth = 目標 DUT 是從第一顆算起的第幾顆 = Address - S + 1 (S = 清單裡之前最近一個 INIT 的 Address)
#                Pn  = 反饋封包的 payload 數 (Excel 的 Upstream Payload 欄；PING = 0)
#   SET (0x42) 與其他沒有反饋的指令 : 固定 base (預設 70)
BIT_NS = 16 * 26.04

def idle_bits(us):
    return int(math.ceil(us * 1000.0 / BIT_NS - 1e-9)) + 1

def find_s(table, items, idx):
    """idx 之前最近的一個 INIT 的 Address；沒有 -> None"""
    for i in range(min(idx, len(items)) - 1, -1, -1):
        try:
            if resolve(table, items[i]['code']).base == 'INIT':
                return items[i]['addr']
        except ResolveError:
            pass
    return None

def calc_idle(r, addr, s_init, n_dut, base=70):
    """-> (idle bits, 說明文字)"""
    n_dut = max(n_dut, 1)
    fbs = [s.fb for s in r.specs if s.fb is not None]
    if r.base == 'INIT':
        idle = idle_bits(25.42 * n_dut + 13.33)
        text = 'INIT: (25.42x%d + 13.33) us -> %d bits (已含 +1); 最後一顆 DUT 的 Address = %d' % (n_dut, idle, addr + n_dut - 1)
        if addr + n_dut - 1 > 1007:
            text += '  [警告] 超過 1007 (1008~1023 是 MCAT GROUP)'
        return idle, text
    if not fbs:
        return base, '%s 沒有反饋 -> 固定 %d bits' % (r.kind, base)
    if s_init is None:
        return base, '清單裡沒有 INIT，無法算第幾顆 DUT -> 用預設 %d bits' % base
    pn = max(fbs)
    nth = n_dut if addr == 0 else addr - s_init + 1
    if nth < 1:
        return base, '[警告] Address %d 小於 INIT 的 Address %d，不屬於任何 DUT -> 用預設 %d bits' % (addr, s_init, base)
    idle = idle_bits(16.67 * nth + 3.33 * pn + 19.17)
    how = 'Address 0 -> 最後一顆 N' if addr == 0 else 'Address %d - INIT %d + 1' % (addr, s_init)
    text = 'READ: Nth=%d (%s), Pn=%d -> (16.67x%d + 3.33x%d + 19.17) us -> %d bits (已含 +1)' % (nth, how, pn, nth, pn, idle)
    if nth > n_dut:
        text += '  [警告] Nth %d 超過 DUT 總數 N=%d' % (nth, n_dut)
    return idle, text

def fmt_packet(p):
    s, n = p['spec'], p['spec'].psi
    ab = format(p['addr'], '010b')
    cb = format(s.cmd, '07b')
    tag = '' if p['total'] == 1 else '  (%d/%d)' % (p['idx'], p['total'])
    L = []
    L.append('    %s( // %s%s' % ('send_packet_nopay' if n == 0 else 'send_packet', p['code'], tag))
    L.append('        %-18s// idle bits' % ('%d,' % p['idle']))
    L.append("        %-18s// Addr = 0x%03X" % ("10'b%s_%s_%s," % (ab[0:2], ab[2:6], ab[6:10]), p['addr']))
    L.append("        %-18s// PSI  = %d" % ("3'b%s," % format(n, '03b'), n))
    L.append("        %-18s// CMD  = 0x%02X %s" % ("7'b%s_%s," % (cb[0:3], cb[3:7]), s.cmd, p['kind']))
    if n == 0:
        L.append('        "%s"' % p['code'])
    else:
        L.append('        "%s",' % p['code'])
        L.append('        %-18s// %d payload bytes' % ('%d,' % n, n))
        names = []
        for i, v in enumerate(p['pays']):
            names.append('PAY%d=0x%02X%s' % (i, v, '(Sub-CMD)' if (i == 0 and s.sub is not None) else ''))
        first = ', '.join("8'h%02X" % v for v in p['pays']) + ','
        L.append('        %-40s// %s' % (first, ' '.join(names)))
        rest = 8 - n
        if rest > 0:
            L.append('        ' + ','.join(["8'h00"] * rest))
        else:
            L[-1] = L[-1].replace(first, first.rstrip(','))
    L.append('    );')
    return '\n'.join(L)


def build_block(items, table, xlsx_name='AI-instruction.xlsx'):
    out = ['    %s  (auto-generated by packet_gui.py from %s -- 請用 GUI 修改，勿手改)' % (BEGIN_MARK, xlsx_name)]
    errors, n_pk = [], 0
    for i, item in enumerate(items):
        out.append('    // [%d] %s' % (i + 1, item['code']))
        meta = [('code', item['code']), ('addr', item['addr']), ('idle', item['idle'])]
        if item.get('auto'):
            meta.append(('auto', True))
        meta.append(('pay', list(item.get('pay', []))))
        out.append('    ' + ITEM_TAG + json.dumps(OrderedDict(meta), separators=(',', ':')))
        try:
            _, pkts = expand_item(table, item)
        except ResolveError as e:
            errors.append('[%d] %s: %s' % (i + 1, item['code'], e))
            out.append('    // ERROR: %s' % _msg(e))
            continue
        for p in pkts:
            out.append(fmt_packet(p))
            n_pk += 1
    out.append('    ' + END_MARK)
    return '\n'.join(out) + '\n', errors, n_pk


# ----------------------------------------------------------------------------
# patch / read manchester_packet_gen.v
# ----------------------------------------------------------------------------
_MARK_RE = re.compile(r'^[ \t]*// >>> PACKET_GUI_BEGIN.*?^[ \t]*// <<< PACKET_GUI_END[^\n]*\n', re.S | re.M)


def patch_verilog(text, block):
    # 1) CMD_CODE 字串寬度放寬 (send_packet / send_packet_nopay)
    text = re.sub(r'(input\s*)\[8\*\d+:1\](\s*CMD_CODE\s*;)', r'\1[8*%d:1]\2' % CODE_CHARS, text)
    # 2) 已有 marker -> 直接取代
    if _MARK_RE.search(text):
        return _MARK_RE.sub(lambda m: block, text, count=1)
    # 3) 第一次使用: 取代 "PAT_START=1'b1; repeat(...)" 之後、"=== All ... TX packets done" 之前的舊敘述
    m_pat = re.search(r"PAT_START\s*=\s*1'b1\s*;[^\n]*\n", text)
    if not m_pat:
        raise ValueError("找不到 PAT_START=1'b1; (主 initial 區塊)，無法決定插入位置")
    start = m_pat.end()
    m_rep = re.compile(r'[ \t]*repeat\([^\n]*\)\s*@\(posedge ICLK\)\s*;[^\n]*\n').match(text, start)
    if m_rep:
        start = m_rep.end()
    m_end = re.compile(r'^[ \t]*\$display\("\\n=== All', re.M).search(text, start)
    if not m_end:
        raise ValueError('找不到 $display("\\n=== All ... TX packets done") 行，無法決定插入位置')
    return text[:start] + block + '\n' + text[m_end.start():]


def apply_block(path, block):
    """把 block 寫進 Verilog 檔: 保留原檔的換行樣式 (LF/CRLF)，第一次寫入時備份成 path+'.bak'。回傳備份檔路徑。"""
    raw = open(path, 'rb').read()
    try:
        text = raw.decode('utf-8')
    except UnicodeDecodeError:
        raise ValueError('%s 不是 UTF-8 編碼，請先轉成 UTF-8 (例如: iconv -f BIG5 -t UTF-8 檔名 > 新檔名)' % path)
    crlf = '\r\n' in text
    new = patch_verilog(text.replace('\r\n', '\n'), block)
    if crlf:
        new = new.replace('\n', '\r\n')
    bak = path + '.bak'
    if not os.path.exists(bak):
        shutil.copyfile(path, bak)
    with open(path, 'wb') as f:
        f.write(new.encode('utf-8'))
    return bak


def items_from_verilog(text):
    m = _MARK_RE.search(text)
    if not m:
        return []
    items = []
    for line in m.group(0).splitlines():
        line = line.strip()
        if line.startswith(ITEM_TAG):
            items.append(json.loads(line[len(ITEM_TAG):]))
    return items


# ----------------------------------------------------------------------------
# GUI
# ----------------------------------------------------------------------------
def run_gui(xlsx=None, vfile=None, mainloop=True):
    if PY2:
        import Tkinter as tk
        import ttk
        import tkFileDialog as filedialog
        import tkMessageBox as messagebox
    else:
        import tkinter as tk
        from tkinter import ttk, filedialog, messagebox

    def _trace(var, cb):                     # Python 3.6+: trace_add；Python 2: trace
        if hasattr(var, 'trace_add'):
            var.trace_add('write', cb)
        else:
            var.trace('w', cb)

    class App(tk.Tk):
        def __init__(self):
            tk.Tk.__init__(self)
            self.title('Manchester packet generator  -  send_packet statement builder')
            self.geometry('1000x800')
            self.table, self.items, self.resolved, self.sel_idx = OrderedDict(), [], None, None
            self.xlsx_var = tk.StringVar(value=xlsx or '')
            self.v_var = tk.StringVar(value=vfile or '')
            self.code_var, self.addr_var = tk.StringVar(), tk.StringVar(value="'h001")
            self.idle_var = tk.StringVar(value='0')
            self.n_var, self.base_var, self.idle_info = tk.StringVar(value='10'), tk.StringVar(value='70'), tk.StringVar()
            self.info_var, self.addr_info = tk.StringVar(), tk.StringVar()
            self.status_var = tk.StringVar()
            self.pay_vars = [tk.StringVar() for _ in range(8)]
            self._build()
            _trace(self.code_var, lambda *a: self.on_code())
            _trace(self.addr_var, lambda *a: self.on_addr())
            for v in (self.addr_var, self.idle_var, self.n_var, self.base_var):
                _trace(v, lambda *a: self.update_idle_info())
            self.on_addr()
            if xlsx and os.path.exists(xlsx):
                self.load_excel()
            if vfile and os.path.exists(vfile):
                self.load_items_from_v(quiet=True)

        # ---- layout ---------------------------------------------------------
        def _build(self):
            pad = dict(padx=4, pady=2)
            top = ttk.Frame(self); top.pack(fill='x', padx=6, pady=4)
            ttk.Label(top, text='Excel:').grid(row=0, column=0, sticky='e', **pad)
            ttk.Entry(top, textvariable=self.xlsx_var, width=62).grid(row=0, column=1, **pad)
            ttk.Button(top, text='Browse', command=self.pick_xlsx).grid(row=0, column=2, **pad)
            ttk.Button(top, text='Reload', command=self.load_excel).grid(row=0, column=3, **pad)
            ttk.Label(top, text='Verilog:').grid(row=1, column=0, sticky='e', **pad)
            ttk.Entry(top, textvariable=self.v_var, width=62).grid(row=1, column=1, **pad)
            ttk.Button(top, text='Browse', command=self.pick_v).grid(row=1, column=2, **pad)
            ttk.Button(top, text='Load list from .v', command=self.load_items_from_v).grid(row=1, column=3, **pad)

            f = ttk.LabelFrame(self, text=' New packet '); f.pack(fill='x', padx=6, pady=4)
            ttk.Label(f, text='COM_CODE').grid(row=0, column=0, sticky='e', **pad)
            self.code_entry = ttk.Entry(f, textvariable=self.code_var, width=30); self.code_entry.grid(row=0, column=1, sticky='w', **pad)
            ttk.Label(f, text='Address').grid(row=0, column=2, sticky='e', **pad)
            ttk.Entry(f, textvariable=self.addr_var, width=12).grid(row=0, column=3, sticky='w', **pad)
            ttk.Label(f, textvariable=self.addr_info, foreground='#555').grid(row=0, column=4, sticky='w', **pad)
            ttk.Label(f, text='Idle bits (0 = 自動)').grid(row=0, column=5, sticky='e', **pad)
            ttk.Entry(f, textvariable=self.idle_var, width=7).grid(row=0, column=6, sticky='w', **pad)
            lbf = ttk.Frame(f); lbf.grid(row=1, column=1, sticky='w', padx=4)
            self.match_lb = tk.Listbox(lbf, height=5, width=32, exportselection=False)
            sb = ttk.Scrollbar(lbf, command=self.match_lb.yview); self.match_lb.config(yscrollcommand=sb.set)
            self.match_lb.pack(side='left'); sb.pack(side='left', fill='y')
            self.match_lb.bind('<<ListboxSelect>>', self.on_pick_match)
            ttk.Label(f, textvariable=self.info_var, justify='left', wraplength=440, foreground='#003399'
                      ).grid(row=1, column=2, columnspan=5, sticky='nw', **pad)
            self.pay_frame = ttk.Frame(f); self.pay_frame.grid(row=2, column=0, columnspan=7, sticky='w', padx=4, pady=3)
            self.pay_labels, self.pay_entries = [], []
            for i in range(8):
                lb = ttk.Label(self.pay_frame, text='pay%d' % i)
                en = ttk.Entry(self.pay_frame, textvariable=self.pay_vars[i], width=7)
                self.pay_labels.append(lb); self.pay_entries.append(en)
            bf = ttk.Frame(f); bf.grid(row=3, column=0, columnspan=7, sticky='w', padx=4, pady=3)
            ttk.Button(bf, text='Add to list', command=self.on_add).pack(side='left', padx=3)
            ttk.Button(bf, text='Update selected', command=self.on_update).pack(side='left', padx=3)
            ttk.Button(bf, text='Clear form', command=self.on_clear_form).pack(side='left', padx=3)
            sf = ttk.Frame(f); sf.grid(row=4, column=0, columnspan=7, sticky='w', padx=4, pady=3)
            ttk.Label(sf, text='DUT 總數 N').pack(side='left', padx=3)
            ttk.Entry(sf, textvariable=self.n_var, width=5).pack(side='left')
            ttk.Label(sf, text='SET / 預設 Idle').pack(side='left', padx=(12, 3))
            ttk.Entry(sf, textvariable=self.base_var, width=5).pack(side='left')
            ttk.Button(sf, text='重算清單中的自動 Idle', command=self.on_recalc).pack(side='left', padx=12)
            ttk.Label(f, textvariable=self.idle_info, justify='left', wraplength=900, foreground='#006600'
                      ).grid(row=5, column=0, columnspan=7, sticky='w', padx=4, pady=2)
            ttk.Label(bf, text="(數字: 'h10 / 0x10 / 10; 未加前綴視為 16 進位; Idle bits 為 10 進位)", foreground='#777').pack(side='left', padx=10)

            lf = ttk.LabelFrame(self, text=' Packet list (依序送出; 雙擊可載入修改) '); lf.pack(fill='both', expand=True, padx=6, pady=4)
            cols = ('no', 'code', 'addr', 'idle', 'cmd', 'psi', 'pay', 'n')
            self.tree = ttk.Treeview(lf, columns=cols, show='headings', height=7)
            for c, t, w in (('no', '#', 30), ('code', 'COM_CODE', 210), ('addr', 'Addr', 60), ('idle', 'Idle', 80),
                            ('cmd', 'CMD', 100), ('psi', 'PSI', 40), ('pay', 'Payload (pay0..)', 240), ('n', 'Pkts', 40)):
                self.tree.heading(c, text=t); self.tree.column(c, width=w, anchor='w')
            self.tree.pack(side='left', fill='both', expand=True)
            self.tree.bind('<Double-1>', self.on_tree_dbl)
            tb = ttk.Frame(lf); tb.pack(side='left', fill='y', padx=4)
            for t, cmd in (('Up', self.on_up), ('Down', self.on_down), ('Delete', self.on_del), ('Clear all', self.on_clear_all)):
                ttk.Button(tb, text=t, command=cmd, width=10).pack(pady=2)

            pf = ttk.LabelFrame(self, text=' Preview: generated Verilog '); pf.pack(fill='both', expand=True, padx=6, pady=4)
            self.preview = tk.Text(pf, height=14, font=('Courier', 9), wrap='none')
            ys = ttk.Scrollbar(pf, command=self.preview.yview); self.preview.config(yscrollcommand=ys.set)
            self.preview.pack(side='left', fill='both', expand=True); ys.pack(side='left', fill='y')

            bot = ttk.Frame(self); bot.pack(fill='x', padx=6, pady=4)
            ttk.Button(bot, text='Copy statements', command=self.on_copy).pack(side='left', padx=3)
            ttk.Button(bot, text='Write to Verilog', command=self.on_write).pack(side='left', padx=3)
            ttk.Label(bot, textvariable=self.status_var, foreground='#006600').pack(side='left', padx=10)

        # ---- helpers --------------------------------------------------------
        def pick_xlsx(self):
            p = filedialog.askopenfilename(filetypes=[('Excel', '*.xlsx'), ('All', '*.*')])
            if p:
                self.xlsx_var.set(p); self.load_excel()

        def pick_v(self):
            p = filedialog.askopenfilename(filetypes=[('Verilog', '*.v'), ('All', '*.*')])
            if p:
                self.v_var.set(p); self.load_items_from_v(quiet=True)

        def load_excel(self):
            try:
                self.table = load_table(self.xlsx_var.get())
            except Exception as e:
                messagebox.showerror('Excel', '無法讀取 Excel:\n%s' % _msg(e)); return
            self.status_var.set('Excel 載入完成: %d 個指令名稱' % len(self.table))
            self.on_code(); self.refresh()

        def load_items_from_v(self, quiet=False):
            try:
                text = io.open(self.v_var.get(), encoding='utf-8', errors='replace').read()
                items = items_from_verilog(text)
            except Exception as e:
                if not quiet: messagebox.showerror('Verilog', _msg(e))
                return
            self.items = items
            self.status_var.set('已從 .v 載入 %d 筆' % len(items) if items else '.v 內尚無 PACKET_GUI 區塊 (第一次寫入時會自動建立)')
            self.refresh()

        def on_addr(self):
            try:
                v = parse_num(self.addr_var.get()); self.addr_info.set('= 0x%03X (%d)' % (v, v))
            except ValueError:
                self.addr_info.set('?')

        def on_code(self):
            code = self.code_var.get()
            key = norm(code)
            allc = code_list(self.table)
            matches = [c for c in allc if key in c] if key else allc
            self.match_lb.delete(0, 'end')
            for c in matches[:300]: self.match_lb.insert('end', c)
            self.resolved, labels = None, []
            if not self.table:
                self.info_var.set('請先載入 Excel')
            elif not key:
                self.info_var.set('')
            else:
                try:
                    r = resolve(self.table, code)
                    counts = {user_count(s) for s in r.specs}
                    if len(counts) != 1: raise ResolveError('Excel 資料不一致')
                    self.resolved, labels = r, payload_labels(r.specs[0])
                    self.info_var.set(describe(r))
                except ResolveError as e:
                    self.info_var.set('✗ %s' % _msg(e))
            self.show_pay(labels)

        def show_pay(self, labels):
            for lb, en in zip(self.pay_labels, self.pay_entries):
                lb.grid_forget(); en.grid_forget()
            for i, t in enumerate(labels):
                self.pay_labels[i].config(text=t); self.pay_labels[i].grid(row=0, column=2 * i, padx=(8, 2))
                self.pay_entries[i].grid(row=0, column=2 * i + 1)
            self.n_pay_shown = len(labels)

        def on_pick_match(self, _e):
            sel = self.match_lb.curselection()
            if sel: self.code_var.set(self.match_lb.get(sel[0]))

        def _int_var(self, var, default):
            try:
                v = int(var.get().strip())
                return v if v >= 0 else default
            except ValueError:
                return default

        def update_idle_info(self):
            r = self.resolved
            if r is None:
                self.idle_info.set(''); return
            try: addr = parse_num(self.addr_var.get())
            except ValueError: self.idle_info.set(''); return
            pos = self.sel_idx if self.sel_idx is not None and self.sel_idx < len(self.items) else len(self.items)
            idle, text = calc_idle(r, addr, find_s(self.table, self.items, pos), self._int_var(self.n_var, 1), self._int_var(self.base_var, 70))
            head = 'Idle=0 -> 自動: ' if self.idle_var.get().strip() == '0' else '自動計算的建議值 (Idle 不是 0，將照你填的值): '
            self.idle_info.set(head + text)

        def on_recalc(self):
            n = 0
            for i, it in enumerate(self.items):
                if not it.get('auto'): continue
                try:
                    r = resolve(self.table, it['code'])
                    idle, _t = calc_idle(r, it['addr'], find_s(self.table, self.items, i), self._int_var(self.n_var, 1), self._int_var(self.base_var, 70))
                except ResolveError:
                    continue
                if idle != it['idle']:
                    it['idle'] = idle; n += 1
            self.refresh(select=self.sel_idx); self.update_idle_info()
            self.status_var.set('已重算自動 Idle: 更新 %d 筆。請再按 Write 寫入 .v' % n)

        def read_form(self, pos=None):
            r = self.resolved
            if r is None:
                raise ResolveError('COM_CODE 無法辨識，請看上方提示')
            try: addr = parse_num(self.addr_var.get())
            except ValueError as e: raise ResolveError('Address: %s' % _msg(e))
            try: idle = int(self.idle_var.get().strip())
            except ValueError: raise ResolveError('Idle bits 必須是整數')
            pays = []
            for i, lab in enumerate(payload_labels(r.specs[0])):
                try: pays.append(parse_num(self.pay_vars[i].get()))
                except ValueError: raise ResolveError('請填入 %s (0..FF)' % lab)
            item = {'code': r.key, 'addr': addr, 'idle': idle, 'pay': pays}
            if idle == 0:                              # 填 0 -> 自動計算；其他值照填
                pos = len(self.items) if pos is None else pos
                item['idle'] = calc_idle(r, addr, find_s(self.table, self.items, pos), self._int_var(self.n_var, 1), self._int_var(self.base_var, 70))[0]
                item['auto'] = True
            expand_item(self.table, item)
            return item

        def on_add(self):
            try: item = self.read_form(len(self.items))
            except ResolveError as e: messagebox.showwarning('輸入錯誤', _msg(e)); return
            self.items.append(item); self.refresh()

        def on_update(self):
            if self.sel_idx is None or self.sel_idx >= len(self.items):
                messagebox.showinfo('Update', '請先在清單雙擊要修改的項目'); return
            try: item = self.read_form(self.sel_idx)
            except ResolveError as e: messagebox.showwarning('輸入錯誤', _msg(e)); return
            self.items[self.sel_idx] = item; self.refresh()

        def on_clear_form(self):
            self.code_var.set(''); self.sel_idx = None
            for v in self.pay_vars: v.set('')

        def on_tree_dbl(self, _e):
            sel = self.tree.selection()
            if not sel: return
            i = int(self.tree.item(sel[0], 'values')[0]) - 1
            it = self.items[i]; self.sel_idx = i
            self.code_var.set(it['code']); self.addr_var.set("'h%03X" % it['addr']); self.idle_var.set('0' if it.get('auto') else str(it['idle']))
            for v in self.pay_vars: v.set('')
            for k, b in enumerate(it.get('pay', [])): self.pay_vars[k].set('%02X' % b)

        def _sel(self):
            s = self.tree.selection()
            return int(self.tree.item(s[0], 'values')[0]) - 1 if s else None

        def on_up(self):
            i = self._sel()
            if i and i > 0:
                self.items[i - 1], self.items[i] = self.items[i], self.items[i - 1]; self.refresh(select=i - 1)

        def on_down(self):
            i = self._sel()
            if i is not None and i < len(self.items) - 1:
                self.items[i + 1], self.items[i] = self.items[i], self.items[i + 1]; self.refresh(select=i + 1)

        def on_del(self):
            i = self._sel()
            if i is not None:
                del self.items[i]; self.sel_idx = None; self.refresh()

        def on_clear_all(self):
            if self.items and messagebox.askyesno('Clear', '清除整個 packet 清單?'):
                self.items = []; self.refresh()

        def refresh(self, select=None):
            self.tree.delete(*self.tree.get_children())
            for i, it in enumerate(self.items):
                try:
                    r, pk = expand_item(self.table, it)
                    s = r.specs[0]
                    row = (i + 1, it['code'], '0x%03X' % it['addr'], '%d%s' % (it['idle'], ' (auto)' if it.get('auto') else ''), '0x%02X %s' % (s.cmd, r.kind), s.psi,
                           ' '.join('%02X' % b for b in pk[0]['pays']), len(pk))
                except Exception as e:
                    row = (i + 1, it['code'], '0x%03X' % it['addr'], '%d%s' % (it['idle'], ' (auto)' if it.get('auto') else ''), '?', '?', 'ERROR: %s' % _msg(e), 0)
                self.tree.insert('', 'end', iid=str(i), values=row)
            if select is not None: self.tree.selection_set(str(select))
            block, errs, n = build_block(self.items, self.table, os.path.basename(self.xlsx_var.get()) or 'xlsx')
            self.preview.delete('1.0', 'end'); self.preview.insert('end', block)
            self.block, self.errors, self.n_pk = block, errs, n

        def on_copy(self):
            self.clipboard_clear(); self.clipboard_append(self.block); self.status_var.set('已複製到剪貼簿')

        def on_write(self):
            path = self.v_var.get()
            if self.errors:
                messagebox.showerror('清單有錯誤', '\n'.join(self.errors)); return
            try:
                bak = apply_block(path, self.block)
            except Exception as e:
                messagebox.showerror('Verilog', _msg(e)); return
            self.status_var.set('已寫入 %s : %d 筆指令 / %d 個 packet (原檔備份 %s)' % (
                os.path.basename(path), len(self.items), self.n_pk, os.path.basename(bak)))
            messagebox.showinfo('完成', self.status_var.get())

    app = App()
    if mainloop:
        app.mainloop()
    return app


def _find(name, extra=None):
    for d in ([extra] if extra else []) + [os.path.dirname(os.path.abspath(__file__)), os.getcwd()]:
        p = os.path.join(d, name)
        if os.path.exists(p):
            return p
    return ''


def main(argv):
    argv = [_to_text(a) for a in argv]
    if argv and argv[0] == '--check':
        t = load_table(argv[1] if len(argv) > 1 else _find('AI-instruction.xlsx'))
        from collections import Counter
        cnt = Counter(v['category'] for v in t.values())
        _out('%d commands: %s' % (len(t), ', '.join('%s=%d' % kv for kv in sorted(cnt.items()))))
        for name, v in t.items():
            _out('%4d %-34s %-10s %s' % (v['row'], name, v['category'],
                 ' '.join('%s%s' % (k, '' if len(l) == 1 else 'x%d' % len(l)) for k, l in v['kinds'].items())))
        return
    xlsx = argv[0] if argv else _find('AI-instruction.xlsx')
    vfile = argv[1] if len(argv) > 1 else _find('manchester_packet_gen.v') or _find('manchester_packet_gen_SDA_SCL_port_3.v')
    try:
        if PY2:
            import Tkinter as tkmod
            import ttk                                   # noqa: F401  (Python 2.7 內建，確認有 ttk)
        else:
            import tkinter as tkmod
    except ImportError:
        if PY2:
            _die('找不到 Tkinter (Python 2 的視窗模組)。請安裝:\n'
                 '  RHEL/CentOS 7 : sudo yum install tkinter\n'
                 '  Ubuntu/Debian : sudo apt install python-tk\n'
                 '沒有 root 權限時，請改用已含 Tkinter 的 Python (例如 module load / conda)。')
        _die('找不到 tkinter (Python 的視窗模組)。請安裝:\n'
             '  Ubuntu/Debian : sudo apt install python3-tk\n'
             '  RHEL/CentOS/Rocky : sudo yum install python3-tkinter\n'
             '沒有 root 權限時，請改用已含 tkinter 的 Python (例如 module load / conda)。')
    try:
        run_gui(xlsx, vfile)
    except tkmod.TclError as e:
        _die('無法開啟視窗: %s\n請確認有顯示環境: 本機桌面、ssh -X (或 -Y)、VNC / X2Go 等，且環境變數 DISPLAY 有設定。' % _msg(e))


if __name__ == '__main__':
    main(sys.argv[1:])
