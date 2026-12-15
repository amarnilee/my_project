# -*- coding: utf-8 -*-
"""CI: (1) 用 gen_regmodel.py 重新產生 REGMODEL 區塊，和 .v 裡的是否一致 (不一致 = 有人手改區塊，或 Excel 改了但忘記重產)
      (2) 檢查 .v 區塊外的 hook 都還在

  python3 ci/check_regen.py AI-instruction.xlsx manchester_packet_gen_xxx.v [more.v ...]
"""
import os, re, shutil, subprocess, sys, tempfile
from _common import ROOT, read_text, unified

HOOKS = [  # (說明, regex)  都在 REGMODEL 區塊「外面」，gen_regmodel.py 不會幫你補
    ('Monitor 1 呼叫 rm_on_tx', r'^\s*rm_on_tx\s*;'),
    ('Monitor 2 / print_fb_packet 呼叫 rm_on_fb', r'rm_on_fb\s*\('),
    ('print_fb_packet 用 rm_fb_name 查名稱', r'rm_fb_name\s*\(\s*f_cmd'),
    ('測試結束前呼叫 rm_summary', r'^\s*rm_summary\s*;'),
    ('send_packet 填 mon_pay[]', r'mon_pay\s*\['),
    ('Monitor 2 填 fbm_pay[]', r'fbm_pay\s*\['),
]


def main(a):
    if len(a) < 2:
        print(__doc__); return 2
    xlsx, vfiles, bad = a[0], a[1:], 0
    for v in vfiles:
        text = read_text(v)
        for what, rx in HOOKS:
            # 區塊外才算: 先把 REGMODEL 區塊拿掉
            outside = re.sub(r'^[ \t]*// >>> REGMODEL_BEGIN.*?^[ \t]*// <<< REGMODEL_END[^\n]*\n', '', text, flags=re.S | re.M)
            if not re.search(rx, outside, re.M):
                print('FAIL %s: 缺少 hook: %s' % (v, what)); bad += 1
        tmp = tempfile.mkdtemp()
        try:
            t = os.path.join(tmp, os.path.basename(v))
            shutil.copyfile(v, t)
            r = subprocess.run([sys.executable, os.path.join(ROOT, 'gen_regmodel.py'), xlsx, t],
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT, universal_newlines=True)
            if r.returncode != 0:
                print('FAIL %s: gen_regmodel.py 失敗:\n%s' % (v, r.stdout)); bad += 1; continue
            new = read_text(t)
            if new != text:
                print('FAIL %s: REGMODEL 區塊與 Excel 重新產生的結果不同:' % v)
                print(unified(text, new, v, 'regenerated', 80))
                print('→ 請執行 python3 gen_regmodel.py %s %s 並 commit' % (xlsx, v)); bad += 1
            else:
                print('OK   %s: REGMODEL 區塊與 Excel 一致, hook 齊全' % v)
        finally:
            shutil.rmtree(tmp, ignore_errors=True)
    return 1 if bad else 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
