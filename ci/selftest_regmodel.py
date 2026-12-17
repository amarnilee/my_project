# -*- coding: utf-8 -*-
"""CI: 把 .v 裡的 REGMODEL 區塊單獨拿出來，用 iverilog 跑一組固定情境，檢查統計是否符合預期。
涵蓋: SET/READ compare OK / MISMATCH、NO REFERENCE、CRC 錯誤反饋、READ 沒有反饋、ADDRESS OUT OF RANGE、
      MCAT_GROUPS (Address 1008~1022)、Address 0 broadcast (READ 非法 / SET 寫全部 DUT / 沒有 READ 的 SET 不記錄) group 寫入 / 覆蓋 / 沒人加入的 group、READ group 位址非法、
      OTP_DATA / IDENTIFY 反饋「只印出、不進 register model」；INIT FB 記下最後一顆 DUT Address，PING FB 的 Address 必須與它相同。
register 取 Excel 裡第一個資料長度 = 2 byte 的 register (不寫死名稱)。

  python3 ci/selftest_regmodel.py AI-instruction.xlsx manchester_packet_gen_xxx.v
"""
import os, re, subprocess, sys, tempfile
from _common import read_text
import packet_gui as pg
import gen_regmodel as gr

TB = r'''`timescale 1ns/1ps
module selftest;
 reg [7:0] mon_pay [0:7]; reg [7:0] fbm_pay [0:7];
 reg [6:0] mon_cmd; integer mon_n_pay; reg [9:0] mon_addr;
 localparam [7:0] S = 8'h@SUB@;
//@@BODY@@
 task tx; input [9:0] a; input [6:0] c; input integer n; input [7:0] p0, p1, p2;
  begin mon_addr=a; mon_cmd=c; mon_n_pay=n; mon_pay[0]=p0; mon_pay[1]=p1; mon_pay[2]=p2; rm_on_tx; end endtask
 task fb; input [9:0] a; input [7:0] p0, p1, p2; input ok;
  begin fbm_pay[0]=p0; fbm_pay[1]=p1; fbm_pay[2]=p2; rm_on_fb(a,7'h41,3,ok); end endtask
 initial begin
  #1;
  tx(3,RM_MCAT_CMD,2,8'hC0,8'h00,0);          // addr3 -> GRP15 (PAY0 bit7 = don't care)
  tx(5,RM_MCAT_CMD,2,8'h40,8'h02,0);          // addr5 -> GRP2 + GRP15
  tx(1010,RM_MCAT_CMD,2,8'h00,8'h01,0);       // MCAT_GROUPS 目標位址不合法              -> range #1
  tx(1022,7'h42,3,S,8'hA1,8'hA2);             // SET via GRP15 -> DUT3, DUT5
  tx(1009,7'h42,3,S,8'hB1,8'hB2);             // SET via GRP2  -> DUT5 覆蓋
  tx(1015,7'h42,3,S,8'hC1,8'hC2);             // GRP8 沒人加入
  tx(3,7'h41,1,S,0,0); fb(3,S,8'hA1,8'hA2,1); // OK #1
  tx(5,7'h41,1,S,0,0); fb(5,S,8'hB1,8'hB2,1); // OK #2 (被 GRP2 覆蓋)
  tx(5,7'h41,1,S,0,0); fb(5,S,8'hA1,8'hA2,1); // MISMATCH #1
  tx(1010,7'h41,1,S,0,0);                     // READ group 位址 -> grd #1
  tx(1023,7'h42,3,S,1,2);                     // range #2
  tx(7,7'h42,3,S,8'hD1,8'hD2);                // 直接 SET DUT7
  tx(7,7'h41,1,S,0,0); fb(7,S,8'hD1,8'hD2,1); // OK #3
  tx(7,7'h41,1,S,0,0);                        // READ 之後沒有反饋
  tx(7,7'h30,0,0,0,0);                        // 下一個 packet 開始 -> NO FEEDBACK #1
  tx(7,7'h41,1,S,0,0); fb(7,S,8'hD1,8'hD2,0); // CRC 錯誤反饋 -> skip #1
  tx(9,7'h41,1,S,0,0); fb(9,S,8'h11,8'h22,1); // 從未 SET -> no-ref #1
  rm_on_fb(10'd1,7'h18,2,1'b1); rm_on_fb(10'd1,7'h07,4,1'b1);   // OTP_DATA / IDENTIFY 反饋: 只印出，不能影響任何統計
  tx(1023,RM_PING_CMD,0,0,0,0); rm_on_fb(10'd8,RM_PING_CMD,0,1'b1);   // PING FB 但還沒有 INIT FB -> no-ref #2
  tx(3,RM_INIT_CMD,0,0,0,0);    rm_on_fb(10'd8,RM_INIT_CMD,2,1'b1);   // INIT addr 3 (第一顆) / INIT FB 8 (最後一顆) -> DUT 範圍 3..8
  tx(0,RM_PING_CMD,0,0,0,0);    rm_on_fb(10'd8,RM_PING_CMD,0,1'b1);   // PING 可以用 Address 0；FB addr 8 = INIT FB -> OK #4
  tx(1023,RM_PING_CMD,0,0,0,0); rm_on_fb(10'd7,RM_PING_CMD,0,1'b1);   // PING FB addr 7 != 8 -> MISMATCH #2
  tx(1023,RM_PING_CMD,0,0,0,0); rm_on_fb(10'd8,RM_PING_CMD,0,1'b0);   // PING FB CRC 錯 -> skip #2
  tx(1023,RM_PING_CMD,0,0,0,0);                                       // PING 沒有反饋
  tx(7,7'h30,0,0,0,0);                                                // (下一個 packet 開始) -> NO FEEDBACK #2
  // ---- Address 0 (broadcast) ----
  tx(0,7'h41,1,S,0,0);                        // READ 不支援 Address 0               -> bcast #1
  tx(0,7'h07,0,0,0,0);                        // IDENTIFY 不支援 Address 0           -> bcast #2
  tx(0,7'h18,1,8'h05,0,0);                    // OTP_DATA 不支援 Address 0           -> bcast #3
  tx(0,7'h00,0,0,0,0);                        // RESET (SET, 無 payload) 可以用 Address 0: 不報錯
  tx(0,7'h10,6,8'h01,8'h02,8'h03);            // USER_RGB_INTENSITY (SET, 沒有 READ) 可以用 Address 0: 不報錯、不記錄
  tx(0,7'h42,3,S,8'hE1,8'hE2);                // SET Address 0 -> 全部 DUT 都寫入
  tx(11,7'h41,1,S,0,0); fb(11,S,8'hE1,8'hE2,1);   // OK #5 (DUT11 從沒單獨 SET 過)
  tx(3,7'h41,1,S,0,0);  fb(3,S,8'hE1,8'hE2,1);    // OK #6 (DUT3 的舊值被 broadcast 覆蓋)
  tx(0,RM_MCAT_CMD,2,8'h00,8'h01,0);          // MCAT_GROUPS Address 0 -> 全部 DUT 都屬於 GRP[1]
  tx(1008,7'h42,3,S,8'hF1,8'hF2);             // SET GRP[1]
  tx(50,7'h41,1,S,0,0); fb(50,S,8'hF1,8'hF2,1);   // OK #7
  tx(7,7'h41,1,S,0,0);                        // 收尾: 不能有 pending 的東西
  fb(7,S,8'hF1,8'hF2,1);                      // OK #8
  rm_summary; $finish;
 end
'''

EXPECT = dict(ok=8, err=2, noref=2, skip=2, nofb=2, range=2, grd=1, bc=3)


def pick_sim():
    """SIM 環境變數優先; 否則依序找 iverilog, xrun (Cadence), vcs (Synopsys), vsim (Questa)."""
    import shutil
    want = os.environ.get('SIM')
    for n in ([want] if want else ['iverilog', 'xrun', 'vcs', 'vsim']):
        if n and shutil.which(n):
            return n
    return None


VERBOSE = os.environ.get('SELFTEST_VERBOSE') == '1'   # 1 = 印出模擬器指令與完整輸出 (編譯 + 模擬)


def _run(cmd, cwd):
    r = subprocess.run(cmd, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, universal_newlines=True)
    if VERBOSE:
        print('---- $ %s   (cwd=%s, exit=%d)' % (' '.join(cmd), cwd, r.returncode))
        print(r.stdout)
    return r


def run_sim(sim, src, d):
    """編譯並執行 selftest.v, 回傳 log 文字; 失敗回傳 None (已印錯誤)."""
    if sim == 'iverilog':
        out = os.path.join(d, 'a.out')
        r = _run(['iverilog', '-g2012', '-o', out, src], d)
        if r.returncode:
            print('FAIL: iverilog 編譯失敗\n' + r.stdout); return None
        return _run(['vvp', out], d).stdout
    if sim == 'xrun':
        r = _run(['xrun', '-sv', '-quiet', src], d)
    elif sim == 'vcs':
        r = _run(['vcs', '-sverilog', '-full64', '-q', src, '-o', 'simv'], d)
        if r.returncode:
            print('FAIL: vcs 編譯失敗\n' + r.stdout); return None
        r = _run([os.path.join(d, 'simv'), '-q'], d)
    elif sim == 'vsim':
        r = _run(['vsim', '-c', '-do', 'vlog -sv %s; vsim -c work.selftest -do "run -all; quit -f"; quit' % src], d)
    else:
        print('FAIL: 不支援的模擬器 SIM=%s' % sim); return None
    return r.stdout


def main(a):
    if len(a) != 2:
        print(__doc__); return 2
    table = pg.load_table(a[0])
    regs = [r for r in gr.collect(table, gr.parse_rows(gr.DEFAULT_ROWS)) if r['n'] == 2]
    if not regs:
        print('FAIL: Excel 裡找不到資料長度 = 2 byte 的 register，無法跑 selftest'); return 1
    sub = regs[0]['sub']
    text = read_text(a[1])
    m = re.search(r'^[ \t]*// >>> REGMODEL_BEGIN.*?^[ \t]*// <<< REGMODEL_END[^\n]*\n', text, re.S | re.M)
    if not m:
        print('FAIL: %s 沒有 REGMODEL 區塊' % a[1]); return 1
    d = tempfile.mkdtemp()
    src = os.path.join(d, 'selftest.v')
    # 先宣告 (REGMODEL 區塊: localparam / reg / task), 再放使用它們的 testbench 本體;
    # VCS / xrun 不允許在宣告之前使用識別字 (iverilog 允許)
    head, body = TB.replace('@SUB@', '%02X' % sub).split('//@@BODY@@\n')
    open(src, 'w').write(head + m.group(0) + body + 'endmodule\n')
    sim = pick_sim()
    if sim is None:
        print('SKIP selftest: 找不到模擬器 (iverilog / xrun / vcs / vsim)。'
              '本機沒有模擬器可略過；GitHub CI 會自動安裝 iverilog 再跑。'
              '要強制失敗請設環境變數 SELFTEST_REQUIRE=1，指定模擬器請設 SIM=iverilog|xrun|vcs|vsim')
        return 1 if os.environ.get('SELFTEST_REQUIRE') == '1' else 0
    if VERBOSE:
        print('---- simulator: %s   work dir: %s   (selftest.v = %s)' % (sim, d, src))
    log = run_sim(sim, src, d)
    if log is None:
        return 1
    mm = re.search(r'compare OK=(\d+)\s+ERROR=(\d+)\s+no-reference=(\d+)\s+CRC-error FB=(\d+)\s+NO-FEEDBACK=(\d+)\s+ADDR-OUT-OF-RANGE=(\d+)\s+ILLEGAL-GRP-READ=(\d+)\s+ILLEGAL-BCAST-READ=(\d+)', log)
    if not mm:
        print('FAIL: 找不到 REGMODEL summary\n' + log[-1500:]); return 1
    got = dict(zip(('ok', 'err', 'noref', 'skip', 'nofb', 'range', 'grd', 'bc'), map(int, mm.groups())))
    bad = [(k, EXPECT[k], got[k]) for k in EXPECT if EXPECT[k] != got[k]]
    for k in ('DUT range    : 3 .. 8  (6 DUTs', 'DUT addr    4 : SET=', '(outside INIT range)', 'ILLEGAL READ TO BROADCAST ADDRESS', 'SET  broadcast addr 0', 'MCAT_GROUPS DUT addr 0 (broadcast', 'PING compare OK', 'PING feedback addr 8 : NO REFERENCE', 'INIT FB : last DUT address = 8', 'MCAT_GROUPS DUT addr 3', 'SET  GRP[15] (addr 1022)', 'SET  GRP[2] (addr 1009)', 'no instance belongs'):
        if k not in log:
            bad.append(('log 缺少: ' + k, '', ''))
    if bad:
        print('FAIL: selftest 結果與預期不同 (register sub=0x%02X):' % sub)
        for k, e, g in bad:
            print('   %-10s expected %s, got %s' % (k, e, g))
        print(log[-2500:]); return 1
    print('OK   REGMODEL selftest (register %s sub=0x%02X): %s' % (regs[0]['name'], sub, got)); return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
