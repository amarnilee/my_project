# -*- coding: utf-8 -*-
"""CI 腳本共用: 讓 ci/ 底下的腳本可以 import 放在 repo 根目錄的 packet_gui.py / gen_regmodel.py"""
import os, sys
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if ROOT not in sys.path:
    sys.path.insert(0, ROOT)


def read_text(path):
    return open(path, 'rb').read().decode('utf-8').replace('\r\n', '\n')


def unified(a, b, na, nb, limit=60):
    import difflib
    d = list(difflib.unified_diff(a.splitlines(), b.splitlines(), na, nb, lineterm='', n=1))
    if len(d) > limit:
        d = d[:limit] + ['... (%d more diff lines)' % (len(d) - limit)]
    return '\n'.join(d)
