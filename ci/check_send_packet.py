# -*- coding: utf-8 -*-
"""CI: .v 裡 PACKET_GUI 區塊的每一筆 send_packet，是否仍與目前的 AI-instruction.xlsx 一致。
做法: 讀出區塊裡的 GUI_ITEM (code/addr/idle/pay)，用 packet_gui 依「目前 Excel」重新展開，和 .v 裡現有文字比較。
Excel 改了 CMD / PSI / Sub-CMD、或某個 instruction 被刪除 → 這裡會 fail，並指出是第幾筆。

  python3 ci/check_send_packet.py AI-instruction.xlsx manchester_packet_gen_xxx.v [more.v ...]
"""
import re, sys
from _common import read_text, unified
import packet_gui as pg


def main(a):
    if len(a) < 2:
        print(__doc__); return 2
    table = pg.load_table(a[0])
    bad = 0
    for v in a[1:]:
        text = read_text(v)
        m = pg._MARK_RE.search(text)
        if not m:
            print('FAIL %s: 找不到 PACKET_GUI 區塊' % v); bad += 1; continue
        items = pg.items_from_verilog(text)
        block, errors, n_pk = pg.build_block(items, table)
        old, new = m.group(0).splitlines()[1:], block.splitlines()[1:]      # 第一行是標題
        if errors:
            print('FAIL %s: %d 筆在目前的 Excel 下無法展開:' % (v, len(errors)))
            for e in errors:
                print('   ' + e)
            bad += 1
        if old != new:
            print('FAIL %s: send_packet 與目前 Excel 不一致 (%d 筆 item, %d 個 packet):' % (v, len(items), n_pk))
            print(unified('\n'.join(old), '\n'.join(new), v, 'regenerated from Excel', 80))
            print('→ 開 GUI 載入此 .v，檢查受影響的項目 (Edit selected → Update item)，再 Write to Verilog'); bad += 1
        elif not errors:
            print('OK   %s: %d 筆 item / %d 個 packet 與 Excel 一致' % (v, len(items), n_pk))
    return 1 if bad else 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
