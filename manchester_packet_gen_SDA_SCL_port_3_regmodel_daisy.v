// =============================================================================
// manchester_packet_gen.v  — Manchester packet generator + DUT feedback monitor
//
// Ports
//   SDA_O_P : output. TX Manchester packet 給 DUT (idle = HIGH)
//   SDA_OE_P: output. SDA_O_P 的 output enable (active-high)：packet 傳送期間為 1，其餘為 0
//             → 上層用它控制共用的 inout 線，避免和 DUT 反饋時同時驅動
//   SDA_I_P : input.  DUT 反饋 packet 的資料 (由 SCL_I_N 取樣)
//   SCL_I_N : input.  DUT 反饋時的同步 CLK (idle = HIGH)
//   SCL_O_N : output. 本 module 不產生 CLK，固定輸出 idle HIGH
//   (SDA/SCL 的 in/out 如何接成 bus 由上層決定，例如 wired-AND)
//
// Packet format (TX 與 DUT 反饋相同):
//   Preamble(1010) | Addr(10b) | PSI(3b) | CMD(7b) | Payload(8b x N) | CRC8(8b)
// CRC8: poly=0x2F, init=0x00, no reflection, no final XOR
//       CRC 範圍 = Preamble+Addr+PSI+CMD+Payload (bit-stream 打包，3 byte header)
//
// Monitor 1 (產生的 packet):
//   cmd == 7'h0B 且 n_pay>=1 且 pay0[3]==1 → DUT 反饋用 SCL_I_N 的 FALLING edge 取樣 SDA_I_P
//   其他情形（含沒有 cmd=0B 的 packet）     → 用 SCL_I_N 的 RISING  edge 取樣 SDA_I_P
//
// Monitor 2 (DUT 反饋):
//   SCL_I_N 離開 idle(HIGH) 開始出現 CLK 後，依上面決定的 edge 取樣 SDA_I_P（不做
//   Manchester decode）；SCL_I_N 超過 FB_TIMEOUT_ICLK 個 ICLK 沒有 edge 視為 packet 結束，
//   將內容 $display 並檢查 Preamble / CRC。
//
// Register model (由 AI-instruction.xlsx 產生，見 REGMODEL_BEGIN ~ REGMODEL_END):
//   DUT 可串接 (Address = 1..RM_NDUT，預設 100)，每個 Address 各有一份 register model。
//   Monitor 1 把 testbench 送出的 SET(0x42) 資料記進「該 Address」的 model，READ(0x41) 登記為等待反饋；
//   Monitor 2 收到 DUT 反饋的 READ(0x41) 時，與「同 Address」的 model 逐 byte 比較，
//   印出 compare OK / ERROR 與兩邊的資料；沒 SET 過 → NO REFERENCE；READ 沒有反饋 → NO DUT FEEDBACK error。
// =============================================================================

`timescale 1ns/1ps
//`define TestMode2
`define SET_LOADFILE
`include "pattern_include.v"
module manchester_packet_gen (
    //input  wire  ICLK,
    //input  wire  RSTN,
    output    SDA_O_P,           // TX data (idle HIGH)
    output    SDA_OE_P,          // 1 = 本 module 正在驅動 SDA（只在送 packet 期間）
    input     SDA_I_P,           // DUT feedback data
    input     SCL_I_N,           // DUT feedback clock
    output    SCL_O_N,           // 固定 HIGH
    output    SCL_OE_N  
);


reg SDA_O_P,SDA_OE_P;
wire SDA_I_P;
wire SCL_I_N,SCL_O_N,SCL_OE_N;
assign SCL_OE_N = 1'b0;
parameter HALF_BIT_ICLK   = 8;    // TX half-bit = 8 ICLK
parameter FB_TIMEOUT_ICLK = 64;   // SCL_I_N 無 edge 超過此 ICLK 數 → 反饋 packet 結束

parameter HALF = 13.02; 
parameter delay_enable_bits = 2;
parameter sim_extend_bits = 100;parameter InTime=1200000;
reg ICLK = 0;
always #HALF ICLK = ~ICLK;
 
reg  RSTN  = 0;
initial begin #1137000; RSTN = 1; end



wire IO1P,IO1N,IO2P,IO2N;
reg PAT_START=1'b0;wire SCAN_RST;
`ifdef ONE_DUT
////////////////////  One DUT here 
VTermEOD_27R u_VTermEOD_1 (.IOP(IO1P), .ION(IO1N));
OSPIC u_OSPIC[1:1] (.IO1_P(IO1P), .IO1_N(IO1N), .IO2_P(IO2P), .IO2_N(IO2N), .SCAN_MODE(SCAN_MODE), .SCAN_RST(SCAN_RST));
VTermEOD_27R u_VTermEOD_2 (.IOP(IO2P), .ION(IO2N));

assign IO1P=PAT_START?SDA_O_P:1'bz;
assign SDA_I_P=SDA_OE_P ? 1'b1:IO1P;
assign SCL_I_N=IO1N;

/////////////////////////
`else
////////////////////////  multiple DUTs 
wire [10:0] IOP;
wire [10:0] ION;

VTermCMOS_27R u_VTermCMOS (.IOP(IOP[0]), .ION(ION[0]));
OSPIC u_OSPIC[10:1] (.IO1_P(IOP[9:0]), .IO1_N(ION[9:0]), .IO2_P(IOP[10:1]), .IO2_N(ION[10:1]), .SCAN_MODE(SCAN_MODE), .SCAN_RST(SCAN_RST));
VTermEOD_27R u_VTermEOD (.IOP(IOP[10]), .ION(ION[10]));

assign IOP[0]=PAT_START?SDA_O_P:1'bz;
assign SDA_I_P=SDA_OE_P?1'b1:IOP[0];
assign SCL_I_N=ION[0];

///////////////////////
`endif
reg SCAN_RST_CLK_input = 0; ///  double EOD ,,using ext SCAN RST clock ,,,also 38.4MHz /////////////
always
begin
#13.02
SCAN_RST_CLK_input = ~SCAN_RST_CLK_input;
end

reg TEST_MODE_START_IN = 1'b0; /// TEST MODE !  
initial
begin
#(InTime-399995)
TEST_MODE_START_IN = 1'b1;
end

assign SCAN_RST = TEST_MODE_START_IN ? SCAN_RST_CLK_input : 1'bz; // SCAN RST as ext clock in 

//////////////////// above for Double EOD ,ext clock input ///////////////////

// ── Output drivers ────────────────────────────────────────────────────────────
initial begin SDA_O_P = 1'b1; SDA_OE_P = 1'b0; end   // idle HIGH, 不驅動
assign  SCL_O_N = 1'b1;             // 本 module 不送 CLK

// ── Events / monitor registers ────────────────────────────────────────────────
event ev_pkt;                     // 一個 packet 開始送出
event ev_tx_done;                 // packet 最後一個 bit 送完，SDA_O_P 已回 idle HIGH

reg [9:0] mon_addr = 10'd0;
reg [2:0] mon_psi  = 3'd0;
reg [6:0] mon_cmd  = 7'd0;
integer   mon_n_pay = 0;
reg [7:0] mon_pay0 = 8'd0;
reg [7:0] mon_pay [0:7];          // [REGMODEL] 本次送出 packet 的全部 payload (PAY0..PAY7)
reg [7:0] fbm_pay [0:7];          // [REGMODEL] 本次 DUT 反饋 packet 的全部 payload

reg fb_sample_falling = 1'b0;     // 0 = SCL_I_N rising edge 取樣(預設), 1 = falling edge 取樣

// ── CRC8 (poly=0x2F, init=0x00) ───────────────────────────────────────────────
function [7:0] crc8_upd;
    input [7:0] crc, data;
    integer i; reg [7:0] c;
    begin
        c = crc ^ data;
        for (i=0; i<8; i=i+1)
            c = c[7] ? ((c<<1)^8'h2F) : (c<<1);
        crc8_upd = c;
    end
endfunction

function [7:0] calc_crc;
    input [9:0] addr; input [2:0] psi; input [6:0] cmd;
    input integer n;
    input [7:0] p0,p1,p2,p3,p4,p5,p6,p7;
    reg [7:0] crc; reg [7:0] pay[0:7];
    begin
        pay[0]=p0;pay[1]=p1;pay[2]=p2;pay[3]=p3;
        pay[4]=p4;pay[5]=p5;pay[6]=p6;pay[7]=p7;
        crc = 8'h00;
        crc = crc8_upd(crc, {4'b1010, addr[9:6]});   // Byte 0
        crc = crc8_upd(crc, {addr[5:0], psi[2:1]});  // Byte 1
        crc = crc8_upd(crc, {psi[0], cmd[6:0]});     // Byte 2
        if (n>=1) crc = crc8_upd(crc, pay[0]);
        if (n>=2) crc = crc8_upd(crc, pay[1]);
        if (n>=3) crc = crc8_upd(crc, pay[2]);
        if (n>=4) crc = crc8_upd(crc, pay[3]);
        if (n>=5) crc = crc8_upd(crc, pay[4]);
        if (n>=6) crc = crc8_upd(crc, pay[5]);
        if (n>=7) crc = crc8_upd(crc, pay[6]);
        if (n>=8) crc = crc8_upd(crc, pay[7]);
        calc_crc = crc;
    end
endfunction

// ── Manchester TX tasks ───────────────────────────────────────────────────────
task man_bit; input bv;
    begin
        if (bv) begin SDA_O_P=0; repeat(HALF_BIT_ICLK)@(posedge ICLK);
                      SDA_O_P=1; repeat(HALF_BIT_ICLK)@(posedge ICLK); end
        else    begin SDA_O_P=1; repeat(HALF_BIT_ICLK)@(posedge ICLK);
                      SDA_O_P=0; repeat(HALF_BIT_ICLK)@(posedge ICLK); end
    end
endtask

task man_byte; input [7:0] d; integer i;
    begin for(i=7;i>=0;i=i-1) man_bit(d[i]); end
endtask

task man_field; input [9:0] d; input integer n; integer i;
    begin for(i=n-1;i>=0;i=i-1) man_bit(d[i]); end
endtask

// ── send_packet task ──────────────────────────────────────────────────────────
// idle_bits 要足夠涵蓋 DUT 反饋 packet 的時間，否則下一個 packet 會和反饋重疊
integer pkt_count = 0;

task send_packet;
    input integer idle_bits;
    input [9:0]   addr;
    input [2:0]   psi;
    input [6:0]   cmd;
    input [8*32:1]  CMD_CODE;
    input integer n_pay;
    input [7:0]   pay0,pay1,pay2,pay3,pay4,pay5,pay6,pay7;
    reg [7:0] crc; integer pn;
    begin
        pn  = pkt_count + 1;
        crc = calc_crc(addr,psi,cmd,n_pay,pay0,pay1,pay2,pay3,pay4,pay5,pay6,pay7);

        // 讓 monitor 觀察這個 packet
        mon_addr = addr; mon_psi = psi; mon_cmd = cmd;
        mon_n_pay = n_pay; mon_pay0 = pay0;
        mon_pay[0]=pay0; mon_pay[1]=pay1; mon_pay[2]=pay2; mon_pay[3]=pay3;      // [REGMODEL]
        mon_pay[4]=pay4; mon_pay[5]=pay5; mon_pay[6]=pay6; mon_pay[7]=pay7;
        -> ev_pkt;

        $display("");
        $display("┌───────────────────────────────────────────────────────┐");
        $display("│  TX Packet #%0d  @ %0t ns", pn, $realtime/1000);
        $display("├───────────────────────────────────────────────────────┤");
        $display("│  Preamble   : 1010  (fixed)");
        $display("│  Address    : %010b = 0x%03X (%0d)", addr, addr, addr);
        $display("│  PSI        : %03b  = 0x%01X (%0d)", psi, psi, psi);
        $display("│  Command    : %07b = 0x%02X (%0d)", cmd, cmd, cmd);
        $display("-  Cmd Code  %0s",CMD_CODE);
        $display("│  N_Payload  : %0d", n_pay);
        if(n_pay>=1)$display("│    PAY[0]   : %08b = 0x%02H",pay0,pay0);
        if(n_pay>=2)$display("│    PAY[1]   : %08b = 0x%02H",pay1,pay1);
        if(n_pay>=3)$display("│    PAY[2]   : %08b = 0x%02H",pay2,pay2);
        if(n_pay>=4)$display("│    PAY[3]   : %08b = 0x%02H",pay3,pay3);
        if(n_pay>=5)$display("│    PAY[4]   : %08b = 0x%02H",pay4,pay4);
        if(n_pay>=6)$display("│    PAY[5]   : %08b = 0x%02H",pay5,pay5);
        if(n_pay>=7)$display("│    PAY[6]   : %08b = 0x%02H",pay6,pay6);
        if(n_pay>=8)$display("│    PAY[7]   : %08b = 0x%02H",pay7,pay7);
        $display("│  CRC8       : %08b = 0x%02H  (poly=0x2F,init=0x00)",crc,crc);
        $display("│  Idle after : %0d bit-periods", idle_bits);
        $display("└───────────────────────────────────────────────────────┘");

        // Transmit
        SDA_O_P = 1'b1; SDA_OE_P = 1'b1;               // 開始驅動 SDA
        repeat(2*HALF_BIT_ICLK*2) @(posedge ICLK);
        man_bit(1);man_bit(0);man_bit(1);man_bit(0);  // Preamble
        man_field(addr, 10);
        man_field({7'b0,psi}, 3);
        man_field({3'b0,cmd}, 7);
        if(n_pay>=1)man_byte(pay0);
        if(n_pay>=2)man_byte(pay1);
        if(n_pay>=3)man_byte(pay2);
        if(n_pay>=4)man_byte(pay3);
        if(n_pay>=5)man_byte(pay4);
        if(n_pay>=6)man_byte(pay5);
        if(n_pay>=7)man_byte(pay6);
        if(n_pay>=8)man_byte(pay7);
        man_byte(crc);
        $display("[%0t ns] TX Packet #%0d done.", $realtime/1000, pn);
        // packet 送完，SDA_O_P 回 idle HIGH 並停止驅動，等 DUT 反饋
        SDA_O_P = 1'b1; repeat(2*HALF_BIT_ICLK*2) @(posedge ICLK);
        SDA_OE_P = 1'b0;
        -> ev_tx_done;
       // $display("[%0t ns] TX Packet #%0d done.", $realtime/1000, pn);
        repeat(idle_bits*HALF_BIT_ICLK*2) @(posedge ICLK);
        pkt_count = pkt_count + 1;
       // $display("[%0t ns] TX Packet #%0d done.", $realtime/1000, pn);
    end
endtask

// =============================================================================
// Monitor 1: 觀察每一個產生的 packet，決定反饋用 SCL_I_N 的哪個 edge 取樣
// =============================================================================
always @(ev_pkt) begin
    if (mon_cmd == 7'h0B && mon_n_pay >= 1 && mon_pay0[3] == 1'b1)
        fb_sample_falling = 1'b1;
    else
        fb_sample_falling = 1'b0;
    /*$display("[%0t ns] MON : CMD=0x%02H n_pay=%0d pay0[3]=%b -> feedback sampled on SCL_I_N %s edge",
             $realtime/1000, mon_cmd, mon_n_pay, mon_pay0[3],
             fb_sample_falling ? "FALL" : "RISE");*/
    rm_on_tx;                     // [REGMODEL] SET 的 payload 記進 register model
end

// =============================================================================
// Monitor 2: DUT 反饋 packet（SDA_I_P 資料, SCL_I_N 同步 CLK）
// =============================================================================
reg     fb_bits [0:127];
integer fb_n         = 0;
integer fb_idle_cnt  = 0;
reg     fb_active    = 1'b0;
integer fb_pkt_count = 0;

// SCL_I_N 離開 idle HIGH（第一個 falling edge）= 反饋開始；之後依選定的 edge 取樣 SDA_I_P
always @(SCL_I_N) begin : fb_sampler
    if (SCL_I_N === 1'b0) fb_active = RSTN;//1'b1; to prevent all interference before RSTN
    if (fb_active) begin
        fb_idle_cnt = 0;
        if ((fb_sample_falling  && SCL_I_N === 1'b0) ||
            (!fb_sample_falling && SCL_I_N === 1'b1)) begin
            if (fb_n < 128) begin
                fb_bits[fb_n] = SDA_I_P;
                fb_n = fb_n + 1;
                if (fb_n == 1) begin
                $display("");
                $display("┌───────────────────────────────────────────────────────┐");
                $display("  DUT FEEDBACK Packet #%0d  @ %0t ns", fb_pkt_count+1, $realtime/1000);
                end
            end
        end
    end
end

// SCL_I_N 一段時間沒有 edge → 反饋 packet 結束
always @(posedge ICLK) begin : fb_timeout
    if (fb_active) begin
        fb_idle_cnt = fb_idle_cnt + 1;
        if (fb_idle_cnt >= FB_TIMEOUT_ICLK) begin
            print_fb_packet;
            fb_active = 1'b0; fb_n = 0; fb_idle_cnt = 0;
        end
    end
end

task print_fb_packet;
    integer i, j, nbytes, npay;
    reg [3:0] f_pre; reg [9:0] f_addr; reg [2:0] f_psi; reg [6:0] f_cmd;
    reg [7:0] f_crc, c_calc, bt;
    reg [7:0] f_pay [0:7];
    reg [8*32:1]  command_code;

    begin
        fb_pkt_count = fb_pkt_count + 1;
        //$display("");
        //$display("┌───────────────────────────────────────────────────────┐");
        //$display("│  DUT FEEDBACK Packet #%0d  @ %0t ns", fb_pkt_count, $realtime/1000);
        $display("│  (SDA_I_P sampled on SCL_I_N %s edge, %0d bits)",
                 fb_sample_falling ? "FALL" : "RISE", fb_n);
        $display("├───────────────────────────────────────────────────────┤");
        if (fb_n < 32 || (fb_n % 8) != 0 || fb_n > 96) begin
            $display("│  *** abnormal length (%0d bits). raw bits:", fb_n);
            $write("│  ");
            for (i=0; i<fb_n; i=i+1) $write("%b", fb_bits[i]);
            $write("\n");
        end else begin
            f_pre = 0;  for (i=0;  i<4;  i=i+1) f_pre  = {f_pre[2:0],  fb_bits[i]};
            f_addr = 0; for (i=4;  i<14; i=i+1) f_addr = {f_addr[8:0], fb_bits[i]};
            f_psi = 0;  for (i=14; i<17; i=i+1) f_psi  = {f_psi[1:0],  fb_bits[i]};
            f_cmd = 0;  for (i=17; i<24; i=i+1) f_cmd  = {f_cmd[5:0],  fb_bits[i]};
            npay = (fb_n - 32) / 8;
            for (j=0; j<npay; j=j+1) begin
                bt = 0;
                for (i=0; i<8; i=i+1) bt = {bt[6:0], fb_bits[24+8*j+i]};
                f_pay[j] = bt;
                fbm_pay[j] = bt;          // [REGMODEL]
            end
            f_crc = 0;
            for (i=fb_n-8; i<fb_n; i=i+1) f_crc = {f_crc[6:0], fb_bits[i]};

            // CRC check: 除了最後一個 byte(CRC) 之外全部 byte 做 CRC8
            c_calc = 8'h00; nbytes = fb_n / 8;
            for (j=0; j<nbytes-1; j=j+1) begin
                bt = 0;
                for (i=0; i<8; i=i+1) bt = {bt[6:0], fb_bits[8*j+i]};
                c_calc = crc8_upd(c_calc, bt);
            end

            // Cmd Code 名稱: 由 gen_regmodel.py 依 AI-instruction.xlsx 產生的 rm_fb_name 查表
            //  CMD 0x41/0x42 -> 依 Sub-CMD (f_pay[0]); INIT(02)/IDENTIFY(07)/PING(08)/OTP_DATA(18) -> 依 CMD
            command_code = rm_fb_name(f_cmd, f_pay[0]);
            //////// above identify sub-commands , commands for DUT FB
            //printing 


            $display("│  Preamble   : %04b  %s", f_pre, (f_pre === 4'b1010) ? "OK" : "BAD (expect 1010)");
            $display("│  Address    : %010b = 0x%03X (%0d)", f_addr, f_addr, f_addr);
            $display("│  PSI        : %03b  = 0x%01X (%0d)", f_psi, f_psi, f_psi);
            $display("│  Command    : %07b = 0x%02X (%0d)", f_cmd, f_cmd, f_cmd);
            $display("│  Cmd Code   : %0s ",command_code);// added command code printing 
            $display("│  N_Payload  : %0d", npay);
            for (j=0; j<npay; j=j+1)
                $display("│    PAY[%0d]   : %08b = 0x%02H", j, f_pay[j], f_pay[j]);
            $display("│  CRC8 (rx)  : %08b = 0x%02H", f_crc, f_crc);
            $display("│  CRC8 (calc): %08b = 0x%02H  -> %s", c_calc, c_calc,
                     (f_crc === c_calc) ? "CRC OK" : "CRC ERROR");
            rm_on_fb(f_addr, f_cmd, npay, (f_crc === c_calc));   // [REGMODEL] 與 Monitor 1 記錄的值比較
        end
        $display("[%0t ns] DUT FB Packet #%0d done.", $realtime/1000, fb_pkt_count);
        $display("└───────────────────────────────────────────────────────┘");
        
    end
endtask

    // >>> REGMODEL_BEGIN  (auto-generated by gen_regmodel.py from AI-instruction.xlsx, rows 3-66,112,113 -- 請用 gen_regmodel.py 重新產生，勿手改)
    // ── Register model: 每個 DUT (依 Address) 各有一份 register 影像，register 定義來自 AI-instruction.xlsx ──
    //   DUT 可串接 (IO2 → 下一顆的 IO1)，Address = 1..RM_NDUT；model 以 packet 的 Address 欄位當索引。
    //   Monitor 1 : testbench 送出 SET(CMD 0x42)  → 把 PAY1.. 記進「該 Address DUT」的 model[sub = PAY0]
    //               testbench 送出 READ(CMD 0x41) → 記為「等待反饋」(Address, sub)
    //   Monitor 2 : DUT 反饋 READ(CMD 0x41)       → 檢查是否為等待中的 (Address, sub)，再與「同一 Address」的 model 逐 byte 比較
    //   每個 READ 都必須有反饋: 下一個 packet 開始前 (或測試結束時) 仍沒有收到有效反饋 → 印 NO DUT FEEDBACK error
    //   資料 byte 數 = Excel 的 SET PSI - 1 (PSI 含 Sub-CMD)，所有 DUT 共用同一份 register 定義。
    //   RM_NDUT 預設 100 (靜態陣列)；最多 1000 顆時改成 1000。SET/READ 的 Address 超出 1..RM_NDUT → 報 ADDRESS OUT OF RANGE error (不建 model)。
    parameter RM_NDUT   = 100;             // 最多幾顆 DUT (Address 1..RM_NDUT)
    parameter RM_VERBOSE = 1;              // 1 = Monitor 1 記錄 SET 時也 print 一行
    //   Address 1008..1022 = MCAT group 位址 (MCAT_GRP[1..15])，是合法位址，但「只能 SET (write)，不能 READ」:
    //     MCAT_GROUPS (CMD RM_MCAT_CMD, PAY0/PAY1) 設定「Packet Address 那顆 instance」屬於哪些 group:
    //         16-bit {PAY0,PAY1} 中 PAY0[6:0] = GRP15..GRP9 (PAY0[7] don't care), PAY1[7:0] = GRP8..GRP1 (bit=1 → 屬於該 group；每次 MCAT_GROUPS 取代原設定)
    //         例: PAY0=0x40 PAY1=0x00 → GRP[15]；PAY0=0x00 PAY1=0x01 → GRP[1]；PAY0=0x40 PAY1=0x02 → GRP[2] 與 GRP[15]
    //     SET 到 Address 1008+k-1 (GRP[k]) → 寫進「所有屬於 GRP[k] 的 instance」的 model (同一 register 先寫 GRP[2] 再寫 GRP[15] = 後者覆蓋)
    //     READ 到 Address 1008..1022 → 報 ILLEGAL READ TO GROUP ADDRESS error (不等反饋)
    parameter RM_GRP_BASE = 1008;          // GRP[1] 的 Address
    parameter RM_NGRP     = 15;            // GRP[1..15] → Address 1008..1022
    parameter [6:0] RM_MCAT_CMD = 7'h0D;   // MCAT_GROUPS 的 CMD (Excel)
    //   INIT / PING: INIT 讓各 DUT 產生自己的 Address，INIT FB 的 Address = 「最後一顆 DUT」的 Address (記在 rm_last_addr)。
    //     PING 視為一種 READ: 必須有反饋，而且反饋的 Address 必須等於 INIT FB 的 Address，否則報 compare ERROR。
    //     PING 反饋之前沒有收到 INIT FB → NO REFERENCE；PING 沒有反饋 → NO DUT FEEDBACK；反饋 CRC 錯 → fail。
    parameter [6:0] RM_INIT_CMD = 7'h02;   // INIT 的 CMD (Excel)
    parameter [6:0] RM_PING_CMD = 7'h08;   // PING 的 CMD (Excel)
    //   Address 0 = broadcast (全部 DUT):
//     READ (CMD 0x41 / IDENTIFY / OTP_DATA 等 Excel 裡的 READ 指令，PING 除外) 不支援 Address 0 → 報 ILLEGAL READ TO BROADCAST ADDRESS error，不等反饋
//     PING 可以用 Address 0 (照一般 PING 比對 INIT FB 的 Address)
//     SET (CMD 0x42) Address 0 → 寫進「全部 DUT 1..RM_NDUT」的 model (PSI=0 沒有 payload 就沒有東西可記)
//     MCAT_GROUPS Address 0 → 全部 DUT 都設成同一組 group
//     其他沒有對應 READ 的 SET (RESET、CLEAREVENT、INIT、USER_RGB_*、TEST_MODE ...) 可用 Address 0，model 不記錄、不比對
    reg [9:0]  rm_last_addr = 10'd0;     // 最近一次 INIT FB 回報的 Address (最後一顆 DUT)
    reg        rm_last_ok   = 1'b0;      // 1 = 已收到 INIT FB (rm_last_addr 有效)
    reg [9:0]  rm_init_first = 10'd0;    // 最近一次 INIT 送出的 Address = 第一顆 DUT 的 Address
    reg        rm_init_seen = 1'b0;
    reg        rm_pend_ping = 1'b0;      // 1 = PING 已送出，等待反饋
    real       rm_ping_t    = 0.0;

    reg [7:0]  rm_mem   [0:(RM_NDUT+1)*2048-1];   // rm_mem[(addr*256 + sub)*8 + k] = 該 DUT 第 k+1 個資料 byte (PAY(k+1))
    reg        rm_valid [0:(RM_NDUT+1)*256-1];    // 1 = testbench 已對 (Address, sub) 做過 SET
    reg [3:0]  rm_wlen  [0:(RM_NDUT+1)*256-1];    // 最近一次 SET 實際送的資料 byte 數
    reg [3:0]  rm_len   [0:255];                  // Excel 定義的資料 byte 數 (0 = 此 sub 不在表內)，所有 DUT 共用

    // 每顆 DUT 的統計 (index = Address；index 0 = Address 超出範圍的 packet)
    integer rm_d_wr    [0:RM_NDUT];
    integer rm_d_ok    [0:RM_NDUT];
    integer rm_d_err   [0:RM_NDUT];
    integer rm_d_noref [0:RM_NDUT];
    integer rm_d_nofb  [0:RM_NDUT];
    integer rm_d_skip  [0:RM_NDUT];
    integer rm_cnt_wr = 0, rm_cnt_ok = 0, rm_cnt_err = 0, rm_cnt_noref = 0, rm_cnt_skip = 0, rm_cnt_nofb = 0, rm_cnt_unexp = 0, rm_cnt_range = 0, rm_cnt_grd = 0, rm_cnt_bc = 0;
    reg [14:0] rm_grp [0:RM_NDUT];                // rm_grp[addr][k-1] = 1 → instance addr 屬於 MCAT_GRP[k]

    // 等待反饋的 READ
    reg        rm_pend = 1'b0;
    reg [9:0]  rm_pend_addr = 10'd0;
    reg [7:0]  rm_pend_sub  = 8'd0;
    real       rm_pend_t    = 0.0;

    function rm_is_read_nobc;              // Excel 裡的 READ 指令 (PING 除外): 不支援 Address 0
        input [6:0] cmd;
        begin
            case (cmd)
                7'h07: rm_is_read_nobc = 1'b1;
                7'h18: rm_is_read_nobc = 1'b1;
                7'h41: rm_is_read_nobc = 1'b1;
                default: rm_is_read_nobc = 1'b0;
            endcase
        end
    endfunction

    function integer rm_ix;                // Address -> 統計用 index (超出範圍 = 0)
        input [9:0] a;
        begin rm_ix = (a >= 1 && a <= RM_NDUT) ? a : 0; end
    endfunction

    function [8*32:1] rm_name;
        input [7:0] sub;
        begin
            case (sub)
                8'h00: rm_name = "WAFER_ID";
                8'h02: rm_name = "WAFER_XY";
                8'h04: rm_name = "GROUP04_CALIBRATION";
                8'h05: rm_name = "GROUP05_CALIBRATION";
                8'h06: rm_name = "TEMP_OFFSET_CALIBRATION";
                8'h07: rm_name = "OSCILLATOR_CALIBRATION";
                8'h08: rm_name = "GROUP08_CALIBRATION";
                8'h09: rm_name = "GROUP09_CALIBRATION";
                8'h0A: rm_name = "GROUP0A_CALIBRATION";
                8'h0B: rm_name = "CONFIG_SETUP";
                8'h0C: rm_name = "PART_IDENTIFICATION";
                8'h0D: rm_name = "CUSTOM_PARAMETER";
                8'h0E: rm_name = "PROTECTION_KEY";
                8'h0F: rm_name = "OTP_CRC_REGION0";
                8'h10: rm_name = "RLED_CHANNEL_LUT00";
                8'h11: rm_name = "RLED_CHANNEL_LUT01";
                8'h12: rm_name = "RLED_CHANNEL_LUT02";
                8'h13: rm_name = "RLED_CHANNEL_LUT03";
                8'h14: rm_name = "RLED_CHANNEL_LUT04";
                8'h15: rm_name = "RLED_CHANNEL_LUT05";
                8'h16: rm_name = "RLED_CHANNEL_LUT06";
                8'h17: rm_name = "RLED_CHANNEL_LUT07";
                8'h18: rm_name = "SINK_CURRENT_RED_NIGHT";
                8'h19: rm_name = "SINK_CURRENT_RED_DAY";
                8'h1A: rm_name = "RLED_MAX_PWM_NIGHT";
                8'h1C: rm_name = "RLED_MAX_PWM_DAY";
                8'h1F: rm_name = "OTP_CRC_REGION1";
                8'h20: rm_name = "GLED_CHANNEL_LUT00";
                8'h21: rm_name = "GLED_CHANNEL_LUT01";
                8'h22: rm_name = "GLED_CHANNEL_LUT02";
                8'h23: rm_name = "GLED_CHANNEL_LUT03";
                8'h24: rm_name = "GLED_CHANNEL_LUT04";
                8'h25: rm_name = "GLED_CHANNEL_LUT05";
                8'h26: rm_name = "GLED_CHANNEL_LUT06";
                8'h27: rm_name = "GLED_CHANNEL_LUT07";
                8'h28: rm_name = "SINK_CURRENT_GREEN_NIGHT";
                8'h29: rm_name = "SINK_CURRENT_GREEN_DAY";
                8'h2A: rm_name = "GLED_MAX_PWM_NIGHT";
                8'h2C: rm_name = "GLED_MAX_PWM_DAY";
                8'h2F: rm_name = "OTP_CRC_REGION2";
                8'h30: rm_name = "BLED_CHANNEL_LUT00";
                8'h31: rm_name = "BLED_CHANNEL_LUT01";
                8'h32: rm_name = "BLED_CHANNEL_LUT02";
                8'h33: rm_name = "BLED_CHANNEL_LUT03";
                8'h34: rm_name = "BLED_CHANNEL_LUT04";
                8'h35: rm_name = "BLED_CHANNEL_LUT05";
                8'h36: rm_name = "BLED_CHANNEL_LUT06";
                8'h37: rm_name = "BLED_CHANNEL_LUT07";
                8'h38: rm_name = "SINK_CURRENT_BLUE_NIGHT";
                8'h39: rm_name = "SINK_CURRENT_BLUE_DAY";
                8'h3A: rm_name = "BLED_MAX_PWM_NIGHT";
                8'h3C: rm_name = "BLED_MAX_PWM_DAY";
                8'h3F: rm_name = "OTP_CRC_REGION3";
                8'h80: rm_name = "CMOS_DRV";
                8'h81: rm_name = "LVDS_SR_ADJUST";
                default: rm_name = "(not in table)";
            endcase
        end
    endfunction

    // print_fb_packet 用: DUT 反饋 (cmd, pay0) -> 名稱。只用來印出，不做 compare
    // CMD 0x41/0x42 依 Sub-CMD 查 register 名; INIT / IDENTIFY / PING / OTP_DATA 依 CMD
    function [8*32:1] rm_fb_name;
        input [6:0] cmd; input [7:0] pay0;
        begin
            case (cmd)
                7'h02: rm_fb_name = "INIT";
                7'h07: rm_fb_name = "IDENTIFY";
                7'h08: rm_fb_name = "PING";
                7'h18: rm_fb_name = "OTP_DATA";
                7'h41, 7'h42: begin
                    case (pay0)
                        8'h00: rm_fb_name = "WAFER_ID";
                        8'h02: rm_fb_name = "WAFER_XY";
                        8'h04: rm_fb_name = "GROUP04_CALIBRATION";
                        8'h05: rm_fb_name = "GROUP05_CALIBRATION";
                        8'h06: rm_fb_name = "TEMP_OFFSET_CALIBRATION";
                        8'h07: rm_fb_name = "OSCILLATOR_CALIBRATION";
                        8'h08: rm_fb_name = "GROUP08_CALIBRATION";
                        8'h09: rm_fb_name = "GROUP09_CALIBRATION";
                        8'h0A: rm_fb_name = "GROUP0A_CALIBRATION";
                        8'h0B: rm_fb_name = "CONFIG_SETUP";
                        8'h0C: rm_fb_name = "PART_IDENTIFICATION";
                        8'h0D: rm_fb_name = "CUSTOM_PARAMETER";
                        8'h0E: rm_fb_name = "PROTECTION_KEY";
                        8'h0F: rm_fb_name = "OTP_CRC_REGION0";
                        8'h10: rm_fb_name = "RLED_CHANNEL_LUT00";
                        8'h11: rm_fb_name = "RLED_CHANNEL_LUT01";
                        8'h12: rm_fb_name = "RLED_CHANNEL_LUT02";
                        8'h13: rm_fb_name = "RLED_CHANNEL_LUT03";
                        8'h14: rm_fb_name = "RLED_CHANNEL_LUT04";
                        8'h15: rm_fb_name = "RLED_CHANNEL_LUT05";
                        8'h16: rm_fb_name = "RLED_CHANNEL_LUT06";
                        8'h17: rm_fb_name = "RLED_CHANNEL_LUT07";
                        8'h18: rm_fb_name = "SINK_CURRENT_RED_NIGHT";
                        8'h19: rm_fb_name = "SINK_CURRENT_RED_DAY";
                        8'h1A: rm_fb_name = "RLED_MAX_PWM_NIGHT";
                        8'h1C: rm_fb_name = "RLED_MAX_PWM_DAY";
                        8'h1F: rm_fb_name = "OTP_CRC_REGION1";
                        8'h20: rm_fb_name = "GLED_CHANNEL_LUT00";
                        8'h21: rm_fb_name = "GLED_CHANNEL_LUT01";
                        8'h22: rm_fb_name = "GLED_CHANNEL_LUT02";
                        8'h23: rm_fb_name = "GLED_CHANNEL_LUT03";
                        8'h24: rm_fb_name = "GLED_CHANNEL_LUT04";
                        8'h25: rm_fb_name = "GLED_CHANNEL_LUT05";
                        8'h26: rm_fb_name = "GLED_CHANNEL_LUT06";
                        8'h27: rm_fb_name = "GLED_CHANNEL_LUT07";
                        8'h28: rm_fb_name = "SINK_CURRENT_GREEN_NIGHT";
                        8'h29: rm_fb_name = "SINK_CURRENT_GREEN_DAY";
                        8'h2A: rm_fb_name = "GLED_MAX_PWM_NIGHT";
                        8'h2C: rm_fb_name = "GLED_MAX_PWM_DAY";
                        8'h2F: rm_fb_name = "OTP_CRC_REGION2";
                        8'h30: rm_fb_name = "BLED_CHANNEL_LUT00";
                        8'h31: rm_fb_name = "BLED_CHANNEL_LUT01";
                        8'h32: rm_fb_name = "BLED_CHANNEL_LUT02";
                        8'h33: rm_fb_name = "BLED_CHANNEL_LUT03";
                        8'h34: rm_fb_name = "BLED_CHANNEL_LUT04";
                        8'h35: rm_fb_name = "BLED_CHANNEL_LUT05";
                        8'h36: rm_fb_name = "BLED_CHANNEL_LUT06";
                        8'h37: rm_fb_name = "BLED_CHANNEL_LUT07";
                        8'h38: rm_fb_name = "SINK_CURRENT_BLUE_NIGHT";
                        8'h39: rm_fb_name = "SINK_CURRENT_BLUE_DAY";
                        8'h3A: rm_fb_name = "BLED_MAX_PWM_NIGHT";
                        8'h3B: rm_fb_name = "BLED_MAX_PWM_NIGHT";
                        8'h3C: rm_fb_name = "BLED_MAX_PWM_DAY";
                        8'h3D: rm_fb_name = "BLED_MAX_PWM_DAY";
                        8'h3F: rm_fb_name = "OTP_CRC_REGION3";
                        8'h40: rm_fb_name = "CURRENT_PWM_RED";
                        8'h42: rm_fb_name = "CURRENT_PWM_GREEN";
                        8'h44: rm_fb_name = "CURRENT_PWM_BLUE";
                        8'h46: rm_fb_name = "ADC_LOGIC_VOLTAGE";
                        8'h47: rm_fb_name = "ADC_RED_VF";
                        8'h48: rm_fb_name = "ADC_GREEN_VF";
                        8'h49: rm_fb_name = "ADC_BLUE_VF";
                        8'h4A: rm_fb_name = "ADC_TEMPERATURE";
                        8'h60: rm_fb_name = "COMMUNICATION_STATUS";
                        8'h61: rm_fb_name = "ANALOG_STATUS";
                        8'h62: rm_fb_name = "NEW_STATUS";
                        8'h80: rm_fb_name = "CMOS_DRV";
                        8'h81: rm_fb_name = "LVDS_SR_ADJUST";
                        default: rm_fb_name = "(unknown Sub-CMD)";
                    endcase
                end
                default: rm_fb_name = "(unknown CMD)";
            endcase
        end
    endfunction

    task rm_init;
        integer i;
        begin
            for (i = 0; i < (RM_NDUT+1)*256; i = i + 1) begin rm_valid[i] = 1'b0; rm_wlen[i] = 4'd0; end
            for (i = 0; i <= RM_NDUT; i = i + 1) begin
                rm_d_wr[i] = 0; rm_d_ok[i] = 0; rm_d_err[i] = 0; rm_d_noref[i] = 0; rm_d_nofb[i] = 0; rm_d_skip[i] = 0;
            end
            for (i = 0; i <= RM_NDUT; i = i + 1) rm_grp[i] = 15'd0;
            rm_last_ok = 1'b0; rm_pend_ping = 1'b0; rm_init_seen = 1'b0;
            for (i = 0; i < 256; i = i + 1) rm_len[i] = 4'd0;
            // sub : 資料 byte 數 (= SET PSI - 1)
            rm_len[8'h00] = 2;   // WAFER_ID (Excel row 3)
            rm_len[8'h02] = 2;   // WAFER_XY (Excel row 5)
            rm_len[8'h04] = 1;   // GROUP04_CALIBRATION (Excel row 7)
            rm_len[8'h05] = 1;   // GROUP05_CALIBRATION (Excel row 8)
            rm_len[8'h06] = 1;   // TEMP_OFFSET_CALIBRATION (Excel row 9)
            rm_len[8'h07] = 1;   // OSCILLATOR_CALIBRATION (Excel row 10)
            rm_len[8'h08] = 1;   // GROUP08_CALIBRATION (Excel row 11)
            rm_len[8'h09] = 1;   // GROUP09_CALIBRATION (Excel row 12)
            rm_len[8'h0A] = 1;   // GROUP0A_CALIBRATION (Excel row 13)
            rm_len[8'h0B] = 1;   // CONFIG_SETUP (Excel row 14)
            rm_len[8'h0C] = 1;   // PART_IDENTIFICATION (Excel row 15)
            rm_len[8'h0D] = 1;   // CUSTOM_PARAMETER (Excel row 16)
            rm_len[8'h0E] = 5;   // PROTECTION_KEY (Excel row 17)
            rm_len[8'h0F] = 1;   // OTP_CRC_REGION0 (Excel row 18)
            rm_len[8'h10] = 1;   // RLED_CHANNEL_LUT00 (Excel row 19)
            rm_len[8'h11] = 1;   // RLED_CHANNEL_LUT01 (Excel row 20)
            rm_len[8'h12] = 1;   // RLED_CHANNEL_LUT02 (Excel row 21)
            rm_len[8'h13] = 1;   // RLED_CHANNEL_LUT03 (Excel row 22)
            rm_len[8'h14] = 1;   // RLED_CHANNEL_LUT04 (Excel row 23)
            rm_len[8'h15] = 1;   // RLED_CHANNEL_LUT05 (Excel row 24)
            rm_len[8'h16] = 1;   // RLED_CHANNEL_LUT06 (Excel row 25)
            rm_len[8'h17] = 1;   // RLED_CHANNEL_LUT07 (Excel row 26)
            rm_len[8'h18] = 1;   // SINK_CURRENT_RED_NIGHT (Excel row 27)
            rm_len[8'h19] = 1;   // SINK_CURRENT_RED_DAY (Excel row 28)
            rm_len[8'h1A] = 2;   // RLED_MAX_PWM_NIGHT (Excel row 29)
            rm_len[8'h1C] = 2;   // RLED_MAX_PWM_DAY (Excel row 31)
            rm_len[8'h1F] = 1;   // OTP_CRC_REGION1 (Excel row 34)
            rm_len[8'h20] = 1;   // GLED_CHANNEL_LUT00 (Excel row 35)
            rm_len[8'h21] = 1;   // GLED_CHANNEL_LUT01 (Excel row 36)
            rm_len[8'h22] = 1;   // GLED_CHANNEL_LUT02 (Excel row 37)
            rm_len[8'h23] = 1;   // GLED_CHANNEL_LUT03 (Excel row 38)
            rm_len[8'h24] = 1;   // GLED_CHANNEL_LUT04 (Excel row 39)
            rm_len[8'h25] = 1;   // GLED_CHANNEL_LUT05 (Excel row 40)
            rm_len[8'h26] = 1;   // GLED_CHANNEL_LUT06 (Excel row 41)
            rm_len[8'h27] = 1;   // GLED_CHANNEL_LUT07 (Excel row 42)
            rm_len[8'h28] = 1;   // SINK_CURRENT_GREEN_NIGHT (Excel row 43)
            rm_len[8'h29] = 1;   // SINK_CURRENT_GREEN_DAY (Excel row 44)
            rm_len[8'h2A] = 2;   // GLED_MAX_PWM_NIGHT (Excel row 45)
            rm_len[8'h2C] = 2;   // GLED_MAX_PWM_DAY (Excel row 47)
            rm_len[8'h2F] = 1;   // OTP_CRC_REGION2 (Excel row 50)
            rm_len[8'h30] = 1;   // BLED_CHANNEL_LUT00 (Excel row 51)
            rm_len[8'h31] = 1;   // BLED_CHANNEL_LUT01 (Excel row 52)
            rm_len[8'h32] = 1;   // BLED_CHANNEL_LUT02 (Excel row 53)
            rm_len[8'h33] = 1;   // BLED_CHANNEL_LUT03 (Excel row 54)
            rm_len[8'h34] = 1;   // BLED_CHANNEL_LUT04 (Excel row 55)
            rm_len[8'h35] = 1;   // BLED_CHANNEL_LUT05 (Excel row 56)
            rm_len[8'h36] = 1;   // BLED_CHANNEL_LUT06 (Excel row 57)
            rm_len[8'h37] = 1;   // BLED_CHANNEL_LUT07 (Excel row 58)
            rm_len[8'h38] = 1;   // SINK_CURRENT_BLUE_NIGHT (Excel row 59)
            rm_len[8'h39] = 1;   // SINK_CURRENT_BLUE_DAY (Excel row 60)
            rm_len[8'h3A] = 2;   // BLED_MAX_PWM_NIGHT (Excel row 61)
            rm_len[8'h3C] = 2;   // BLED_MAX_PWM_DAY (Excel row 63)
            rm_len[8'h3F] = 1;   // OTP_CRC_REGION3 (Excel row 66)
            rm_len[8'h80] = 1;   // CMOS_DRV (Excel row 112)
            rm_len[8'h81] = 1;   // LVDS_SR_ADJUST (Excel row 113)
        end
    endtask
    initial rm_init;

    // 前一個 READ 若還在等反饋 → 報錯 (在下一個 packet 開始時，以及測試結束時呼叫)
    task rm_chk_nofb;
        integer ix;
        begin
            if (rm_pend_ping) begin
                rm_cnt_nofb = rm_cnt_nofb + 1; rm_d_nofb[0] = rm_d_nofb[0] + 1;
                $display("[REGMODEL] *** NO DUT FEEDBACK *** PING sent @ %0t ns : no valid feedback received (DUT absent, or idle_bits too short)", rm_ping_t);
                rm_pend_ping = 1'b0;
            end
            if (rm_pend) begin
                ix = rm_ix(rm_pend_addr);
                rm_cnt_nofb = rm_cnt_nofb + 1; rm_d_nofb[ix] = rm_d_nofb[ix] + 1;
                $display("[REGMODEL] *** NO DUT FEEDBACK *** READ %0s (sub=0x%02X) to DUT addr %0d, sent @ %0t ns : no valid feedback received (DUT absent, or idle_bits too short)",
                         rm_name(rm_pend_sub), rm_pend_sub, rm_pend_addr, $realtime/1000);
                rm_pend = 1'b0;
            end
        end
    endtask

    // 把 mon_pay[1..nd] 存進 instance a 的 model[sub]
    task rm_store;
        input [9:0] a; input [7:0] sub; input integer nd;
        integer j, key;
        begin
            key = a*256 + sub;
            for (j = 0; j < nd; j = j + 1) rm_mem[key*8 + j] = mon_pay[j+1];
            rm_valid[key] = 1'b1; rm_wlen[key] = nd;
            rm_cnt_wr = rm_cnt_wr + 1; rm_d_wr[a] = rm_d_wr[a] + 1;
        end
    endtask

    // Monitor 1 呼叫: 記錄 testbench 送出的 SET / READ / MCAT_GROUPS
    task rm_on_tx;
        integer j, nd, key, d, g, cnt; reg [7:0] sub, p0, p1; reg [14:0] msk; reg is_grp, addr_ok;
        begin
            rm_chk_nofb;                                           // 上一個 READ / PING 有沒有等到反饋
            if (mon_cmd == RM_INIT_CMD) begin                      // 重新 INIT: 舊的「最後一顆 DUT Address」作廢，等新的 INIT FB
                rm_last_ok = 1'b0; rm_init_first = mon_addr; rm_init_seen = 1'b1;
            end
            is_grp  = (mon_addr >= RM_GRP_BASE && mon_addr < RM_GRP_BASE + RM_NGRP);
            addr_ok = (mon_addr >= 1 && mon_addr <= RM_NDUT);
            if (mon_addr == 10'd0 && rm_is_read_nobc(mon_cmd)) begin   // READ 不支援 broadcast (Address 0)
                rm_cnt_bc = rm_cnt_bc + 1; rm_d_err[0] = rm_d_err[0] + 1;
                $display("[REGMODEL] *** ILLEGAL READ TO BROADCAST ADDRESS *** %0s (CMD 0x%02X) to addr 0 @ %0t ns : READ does not support Address 0 (all DUTs) -> no feedback expected",
                         rm_fb_name(mon_cmd, mon_pay[0]), mon_cmd, $realtime/1000);
            end else if (mon_cmd == RM_MCAT_CMD) begin             // MCAT_GROUPS: 設定 instance 所屬 group
                if (mon_n_pay < 2) begin
                    $display("[REGMODEL] WARNING: MCAT_GROUPS to addr %0d has %0d payload byte(s), need 2 -> ignored", mon_addr, mon_n_pay);
                end else if (!addr_ok && mon_addr != 10'd0) begin
                    rm_cnt_range = rm_cnt_range + 1; rm_d_err[0] = rm_d_err[0] + 1;
                    $display("[REGMODEL] *** ADDRESS OUT OF RANGE *** MCAT_GROUPS to addr %0d @ %0t ns : instance address must be 1..%0d -> not modeled",
                             mon_addr, $realtime/1000, RM_NDUT);
                end else begin
                    p0 = mon_pay[0]; p1 = mon_pay[1];
                    msk = {p0[6:0], p1};
                    if (mon_addr == 10'd0) begin for (d = 1; d <= RM_NDUT; d = d + 1) rm_grp[d] = msk; end   // broadcast: 全部 DUT
                    else rm_grp[mon_addr] = msk;
                    $write("[REGMODEL] MCAT_GROUPS DUT addr %0d%0s : PAY0=0x%02X PAY1=0x%02X -> member of", mon_addr, (mon_addr == 10'd0) ? " (broadcast: all DUTs)" : "", p0, p1);
                    cnt = 0;
                    for (g = 0; g < RM_NGRP; g = g + 1) if (msk[g]) begin $write(" GRP[%0d](addr %0d)", g+1, RM_GRP_BASE+g); cnt = cnt + 1; end
                    if (cnt == 0) $write(" (no group)");
                    $write("\n");
                end
            end else if (mon_cmd == RM_PING_CMD) begin             // PING: 當成 READ，等 DUT 反饋 (Address 必須 = INIT FB 的 Address)
                rm_pend_ping = 1'b1; rm_ping_t = $realtime/1000;
            end else if ((mon_cmd == 7'h41 || mon_cmd == 7'h42) && mon_n_pay >= 1) begin
                sub = mon_pay[0]; nd = mon_n_pay - 1;
                if (is_grp && mon_cmd == 7'h41) begin              // READ 不能用 group 位址
                    rm_cnt_grd = rm_cnt_grd + 1; rm_d_err[0] = rm_d_err[0] + 1;
                    $display("[REGMODEL] *** ILLEGAL READ TO GROUP ADDRESS *** READ %0s (sub=0x%02X) to addr %0d (GRP[%0d]) @ %0t ns : group addresses %0d..%0d are SET(write) only -> no feedback expected",
                             rm_name(sub), sub, mon_addr, mon_addr - RM_GRP_BASE + 1, $realtime/1000, RM_GRP_BASE, RM_GRP_BASE + RM_NGRP - 1);
                end else if (is_grp) begin                         // SET 到 GRP[k]: 寫進所有屬於 GRP[k] 的 instance
                    g = mon_addr - RM_GRP_BASE;
                    if (rm_len[sub] == 0) begin
                        $display("[REGMODEL] SET  sub=0x%02X group addr %0d : not in register table -> not recorded", sub, mon_addr);
                    end else begin
                        cnt = 0;
                        $write("[REGMODEL] SET  GRP[%0d] (addr %0d) %0s (sub=0x%02X) ->", g+1, mon_addr, rm_name(sub), sub);
                        for (d = 1; d <= RM_NDUT; d = d + 1) begin
                            msk = rm_grp[d];
                            if (msk[g]) begin rm_store(d, sub, nd); cnt = cnt + 1; $write(" DUT%0d", d); end
                        end
                        if (cnt == 0) $write(" (no instance belongs to this group, nothing recorded)");
                        else if (RM_VERBOSE) begin
                            $write(" recorded:");
                            for (j = 0; j < nd; j = j + 1) $write(" PAY%0d=0x%02X", j+1, mon_pay[j+1]);
                        end
                        $write("\n");
                        if (nd != rm_len[sub])
                            $display("[REGMODEL] WARNING: SET %0s (sub=0x%02X) to group addr %0d has %0d data byte(s), Excel says %0d",
                                     rm_name(sub), sub, mon_addr, nd, rm_len[sub]);
                    end
                end else if (mon_addr == 10'd0) begin               // SET 到 Address 0: 全部 DUT 都寫入
                    if (rm_len[sub] == 0) begin
                        $display("[REGMODEL] SET  sub=0x%02X addr 0 (broadcast) : not in register table -> not recorded", sub);
                    end else begin
                        for (d = 1; d <= RM_NDUT; d = d + 1) rm_store(d, sub, nd);
                        $write("[REGMODEL] SET  broadcast addr 0 (all DUT 1..%0d) %0s (sub=0x%02X) recorded:", RM_NDUT, rm_name(sub), sub);
                        for (j = 0; j < nd; j = j + 1) $write(" PAY%0d=0x%02X", j+1, mon_pay[j+1]);
                        $write("\n");
                        if (nd != rm_len[sub])
                            $display("[REGMODEL] WARNING: SET %0s (sub=0x%02X) to addr 0 has %0d data byte(s), Excel says %0d",
                                     rm_name(sub), sub, nd, rm_len[sub]);
                    end
                end else if (!addr_ok) begin
                    rm_cnt_range = rm_cnt_range + 1; rm_d_err[0] = rm_d_err[0] + 1;
                    $display("[REGMODEL] *** ADDRESS OUT OF RANGE *** %0s sub=0x%02X to DUT addr %0d @ %0t ns : valid DUT address is 1..%0d (RM_NDUT), broadcast 0 (SET only), group address %0d..%0d (SET only) -> not modeled",
                             (mon_cmd == 7'h41) ? "READ" : "SET ", sub, mon_addr, $realtime/1000, RM_NDUT, RM_GRP_BASE, RM_GRP_BASE + RM_NGRP - 1);
                end else if (mon_cmd == 7'h41) begin               // READ: 登記，等 DUT 反饋
                    rm_pend = 1'b1; rm_pend_addr = mon_addr; rm_pend_sub = sub; rm_pend_t = $realtime/1000;
                end else if (rm_len[sub] == 0) begin
                    $display("[REGMODEL] SET  sub=0x%02X addr=%0d : not in register table -> not recorded", sub, mon_addr);
                end else begin                                     // SET: 記進該 Address 的 model
                    key = mon_addr*256 + sub;
                    rm_store(mon_addr, sub, nd);
                    if (nd != rm_len[sub])
                        $display("[REGMODEL] WARNING: SET %0s (sub=0x%02X) to DUT addr %0d has %0d data byte(s), Excel says %0d",
                                 rm_name(sub), sub, mon_addr, nd, rm_len[sub]);
                    if (RM_VERBOSE) begin
                        $write("[REGMODEL] SET  DUT addr %0d  %0s (sub=0x%02X) recorded:", mon_addr, rm_name(sub), sub);
                        for (j = 0; j < nd; j = j + 1) $write(" PAY%0d=0x%02X", j+1, rm_mem[key*8 + j]);
                        $write("\n");
                    end
                end
            end
        end
    endtask

    // Monitor 2 呼叫: DUT 反饋 (CMD 0x41) 與「同 Address」的 model 比較
    task rm_on_fb;
        input [9:0] addr; input [6:0] cmd; input integer npay; input crc_ok;
        integer j, nd, nmax, bad, key, ix, rix; reg [7:0] sub, e, g; reg do_cmp;
        begin
            // IDENTIFY(0x07) / OTP_DATA(0x18) 的反饋: 只由 print_fb_packet 印出，
            // 不進 register model (不 compare、不算 pending READ、不報 NO REFERENCE)
            if (cmd == RM_INIT_CMD) begin                          // INIT FB: 記下「最後一顆 DUT」的 Address
                if (crc_ok) begin
                    rm_last_addr = addr; rm_last_ok = 1'b1;
                    $display("│  [REGMODEL] INIT FB : last DUT address = %0d (reference for PING feedback)", addr);
                end else
                    $display("│  [REGMODEL] INIT FB CRC ERROR -> last DUT address not recorded");
            end
            if (cmd == RM_PING_CMD) begin                          // PING FB: Address 必須 = INIT FB 的 Address
                ix = rm_ix(addr);
                if (!rm_pend_ping) begin
                    rm_cnt_unexp = rm_cnt_unexp + 1;
                    $display("│  [REGMODEL] WARNING: PING feedback from addr %0d but no PING is pending (unsolicited)", addr);
                end else begin
                    rm_pend_ping = 1'b0;
                    if (!crc_ok) begin
                        rm_cnt_skip = rm_cnt_skip + 1; rm_d_skip[ix] = rm_d_skip[ix] + 1;
                        $display("│  [REGMODEL] PING feedback CRC ERROR -> compare skipped");
                    end else if (!rm_last_ok) begin
                        rm_cnt_noref = rm_cnt_noref + 1; rm_d_noref[ix] = rm_d_noref[ix] + 1;
                        $display("│  [REGMODEL] PING feedback addr %0d : NO REFERENCE (no INIT FB received yet)", addr);
                    end else if (addr === rm_last_addr) begin
                        rm_cnt_ok = rm_cnt_ok + 1; rm_d_ok[ix] = rm_d_ok[ix] + 1;
                        $display("│  [REGMODEL] PING compare OK : feedback addr %0d = INIT FB last DUT addr %0d", addr, rm_last_addr);
                    end else begin
                        rm_cnt_err = rm_cnt_err + 1; rm_d_err[ix] = rm_d_err[ix] + 1;
                        $display("│  [REGMODEL] *** compare ERROR *** : PING feedback addr %0d != INIT FB last DUT addr %0d", addr, rm_last_addr);
                    end
                end
            end
            if (cmd == 7'h41 && npay >= 1) begin
                sub = fbm_pay[0]; nd = npay - 1; ix = rm_ix(addr); do_cmp = 1'b1;
                if (rm_pend) begin
                    rix = rm_ix(rm_pend_addr);
                    if (addr !== rm_pend_addr || sub !== rm_pend_sub) begin
                        rm_cnt_err = rm_cnt_err + 1; rm_d_err[rix] = rm_d_err[rix] + 1; do_cmp = 1'b0;
                        $display("│  [REGMODEL] *** FEEDBACK MISMATCH *** READ was DUT addr %0d sub=0x%02X (sent @ %0t ns), feedback is addr %0d sub=0x%02X -> not compared",
                                 rm_pend_addr, rm_pend_sub, rm_pend_t, addr, sub);
                    end
                    rm_pend = 1'b0;
                end else begin
                    rm_cnt_unexp = rm_cnt_unexp + 1;
                    $display("│  [REGMODEL] WARNING: READ feedback from DUT addr %0d sub=0x%02X but no READ is pending (unsolicited)", addr, sub);
                end
                if (do_cmp) begin
                    key = addr*256 + sub;
                    if (!crc_ok) begin
                        rm_cnt_skip = rm_cnt_skip + 1; rm_d_skip[ix] = rm_d_skip[ix] + 1;
                        $display("│  [REGMODEL] READ DUT addr %0d %0s (sub=0x%02X): feedback CRC ERROR -> compare skipped", addr, rm_name(sub), sub);
                    end else if (ix == 0) begin
                        $display("│  [REGMODEL] READ feedback from addr %0d sub=0x%02X : Address outside model range 1..%0d -> not compared (already reported as ADDRESS OUT OF RANGE)", addr, sub, RM_NDUT);
                    end else if (rm_len[sub] == 0 || !rm_valid[key]) begin
                        rm_cnt_noref = rm_cnt_noref + 1; rm_d_noref[ix] = rm_d_noref[ix] + 1;
                        if (rm_len[sub] == 0)
                            $display("│  [REGMODEL] READ DUT addr %0d sub=0x%02X : not in register table -> no reference", addr, sub);
                        else
                            $display("│  [REGMODEL] READ DUT addr %0d %0s (sub=0x%02X) : NO REFERENCE (never SET by testbench)", addr, rm_name(sub), sub);
                        for (j = 0; j < nd; j = j + 1)
                            $display("│    PAY%0d : SET(Mon1)=--    DUT FB(Mon2)=0x%02X", j+1, fbm_pay[j+1]);
                    end else begin
                        bad = 0;
                        nmax = (nd > rm_wlen[key]) ? nd : rm_wlen[key];
                        $display("│  [REGMODEL] READ DUT addr %0d %0s (sub=0x%02X)   Mon1 SET vs Mon2 FB", addr, rm_name(sub), sub);
                        for (j = 0; j < nmax; j = j + 1) begin
                            if (j >= rm_wlen[key]) begin
                                g = fbm_pay[j+1]; bad = bad + 1;
                                $display("│    PAY%0d : SET(Mon1)=--    DUT FB(Mon2)=0x%02X   MISMATCH (extra byte in feedback)", j+1, g);
                            end else if (j >= nd) begin
                                e = rm_mem[key*8 + j]; bad = bad + 1;
                                $display("│    PAY%0d : SET(Mon1)=0x%02X  DUT FB(Mon2)=--    MISMATCH (byte missing in feedback)", j+1, e);
                            end else begin
                                e = rm_mem[key*8 + j]; g = fbm_pay[j+1];
                                if (e !== g) bad = bad + 1;
                                $display("│    PAY%0d : SET(Mon1)=0x%02X  DUT FB(Mon2)=0x%02X   %s", j+1, e, g, (e !== g) ? "MISMATCH" : "OK");
                            end
                        end
                        if (bad == 0) begin
                            rm_cnt_ok = rm_cnt_ok + 1; rm_d_ok[ix] = rm_d_ok[ix] + 1;
                            $display("│  [REGMODEL] compare OK     : DUT addr %0d %0s (sub=0x%02X, %0d byte)", addr, rm_name(sub), sub, nd);
                        end else begin
                            rm_cnt_err = rm_cnt_err + 1; rm_d_err[ix] = rm_d_err[ix] + 1;
                            $display("│  [REGMODEL] *** compare ERROR *** : DUT addr %0d %0s (sub=0x%02X)  %0d mismatch (SET %0d byte / FB %0d byte)",
                                     addr, rm_name(sub), sub, bad, rm_wlen[key], nd);
                        end
                    end
                end
            end
        end
    endtask

    // 測試結束時呼叫
    task rm_summary;
        integer a; reg rng, act, inr;
        begin
            rm_chk_nofb;                                           // 最後一個 READ 也要有反饋
            $display("");
            $display("=== REGMODEL summary: SET recorded=%0d | compare OK=%0d  ERROR=%0d  no-reference=%0d  CRC-error FB=%0d  NO-FEEDBACK=%0d  ADDR-OUT-OF-RANGE=%0d  ILLEGAL-GRP-READ=%0d  ILLEGAL-BCAST-READ=%0d ===",
                     rm_cnt_wr, rm_cnt_ok, rm_cnt_err, rm_cnt_noref, rm_cnt_skip, rm_cnt_nofb, rm_cnt_range, rm_cnt_grd, rm_cnt_bc);
            // 每顆 DUT 的統計: INIT (第一顆 Address) 到 INIT FB (最後一顆 Address) 之間的 DUT 全部列出；範圍外有動作的另外列
            rng = rm_init_seen && rm_last_ok && (rm_init_first >= 1) && (rm_init_first <= rm_last_addr) && (rm_last_addr <= RM_NDUT);
            if (rng)
                $display("    DUT range    : %0d .. %0d  (%0d DUTs; first = INIT address, last = INIT FB address)",
                         rm_init_first, rm_last_addr, rm_last_addr - rm_init_first + 1);
            else if (rm_init_seen && rm_last_ok)
                $display("    DUT range    : INIT addr %0d / INIT FB addr %0d is not a valid range within 1..%0d (RM_NDUT) -> listing DUTs with activity only",
                         rm_init_first, rm_last_addr, RM_NDUT);
            else
                $display("    DUT range    : unknown (no INIT FB received) -> listing DUTs with activity only");
            for (a = 1; a <= RM_NDUT; a = a + 1) begin
                act = rng ? (rm_d_ok[a] + rm_d_err[a] + rm_d_noref[a] + rm_d_nofb[a] + rm_d_skip[a] != 0)
                          : (rm_d_wr[a] + rm_d_ok[a] + rm_d_err[a] + rm_d_noref[a] + rm_d_nofb[a] + rm_d_skip[a] != 0);
                inr = rng && (a >= rm_init_first) && (a <= rm_last_addr);
                if (inr || act) begin
                    $write("    DUT addr %4d : ", a);
                    $write("SET=%0d  OK=%0d  ERROR=%0d  no-ref=%0d  CRC-err=%0d  no-FB=%0d", rm_d_wr[a], rm_d_ok[a], rm_d_err[a], rm_d_noref[a], rm_d_skip[a], rm_d_nofb[a]);
                    if (rng && !inr) $write("   (outside INIT range)");
                    $write("\n");
                end
            end
            if (rm_d_wr[0] + rm_d_ok[0] + rm_d_err[0] + rm_d_noref[0] + rm_d_nofb[0] + rm_d_skip[0] != 0)
                $display("    other addr   : SET=%0d  OK=%0d  ERROR=%0d  no-ref=%0d  CRC-err=%0d  no-FB=%0d",
                         rm_d_wr[0], rm_d_ok[0], rm_d_err[0], rm_d_noref[0], rm_d_skip[0], rm_d_nofb[0]);
            if (rm_cnt_err + rm_cnt_nofb + rm_cnt_skip + rm_cnt_range + rm_cnt_grd + rm_cnt_bc != 0)
                $display("=== REGMODEL RESULT: *** FAIL : %0d compare error, %0d no-feedback, %0d CRC-error feedback, %0d address out of range, %0d illegal READ to group address, %0d illegal READ to broadcast address ***",
                         rm_cnt_err, rm_cnt_nofb, rm_cnt_skip, rm_cnt_range, rm_cnt_grd, rm_cnt_bc);
            else if (rm_cnt_ok == 0)  $display("=== REGMODEL RESULT: no register compare was performed ===");
            else                      $display("=== REGMODEL RESULT: ALL COMPARES PASSED ===");
        end
    endtask
    // <<< REGMODEL_END

// ── Main: define packet sequence here ─────────────────────────────────────────
//   send_packet_nopay (idle, addr, psi, cmd)
//   send_packet_1pay / 2pay / 4pay / 8pay (idle, addr, psi, cmd, pay0..)
//   send_packet       (idle, addr, psi, cmd, n_pay, pay0..pay7)  ← 通用版
initial begin
    SDA_O_P = 1'b1; SDA_OE_P = 1'b0;
    wait(RSTN); @(posedge ICLK);
    repeat(20*HALF_BIT_ICLK*2) @(posedge ICLK);
    PAT_START=1'b1;
    repeat(20*HALF_BIT_ICLK*2) @(posedge ICLK);
    // >>> PACKET_GUI_BEGIN  (auto-generated by packet_gui.py from AI-instruction.xlsx -- 請用 GUI 修改，勿手改)
    // [1] SET_CONFIG_SETUP
    // GUI_ITEM {"code":"SET_CONFIG_SETUP","addr":1,"idle":70,"pay":[1]}
    send_packet( // SET_CONFIG_SETUP
        70,               // idle bits
        10'b00_0000_0001, // Addr = 0x001
        3'b010,           // PSI  = 2
        7'b100_0010,      // CMD  = 0x42 SET
        "SET_CONFIG_SETUP",
        2,                // 2 payload bytes
        8'h0B, 8'h01,                           // PAY0=0x0B(Sub-CMD) PAY1=0x01
        8'h00,8'h00,8'h00,8'h00,8'h00,8'h00
    );
    // [2] INIT
    // GUI_ITEM {"code":"INIT","addr":1,"idle":70,"pay":[]}
    send_packet_nopay( // INIT
        70,               // idle bits
        10'b00_0000_0001, // Addr = 0x001
        3'b000,           // PSI  = 0
        7'b000_0010,      // CMD  = 0x02 SET
        "INIT"
    );
    // [3] MCAT_GROUPS
    // GUI_ITEM {"code":"MCAT_GROUPS","addr":3,"idle":70,"pay":[64,0]}
    send_packet( // MCAT_GROUPS
        70,               // idle bits
        10'b00_0000_0011, // Addr = 0x003
        3'b010,           // PSI  = 2
        7'b000_1101,      // CMD  = 0x0D SET
        "MCAT_GROUPS",
        2,                // 2 payload bytes
        8'h40, 8'h00,                           // PAY0=0x40 PAY1=0x00
        8'h00,8'h00,8'h00,8'h00,8'h00,8'h00
    );
    // [4] SET_WAFER_ID
    // GUI_ITEM {"code":"SET_WAFER_ID","addr":3,"idle":70,"pay":[3,3]}
    send_packet( // SET_WAFER_ID
        70,               // idle bits
        10'b00_0000_0011, // Addr = 0x003
        3'b011,           // PSI  = 3
        7'b100_0010,      // CMD  = 0x42 SET
        "SET_WAFER_ID",
        3,                // 3 payload bytes
        8'h00, 8'h03, 8'h03,                    // PAY0=0x00(Sub-CMD) PAY1=0x03 PAY2=0x03
        8'h00,8'h00,8'h00,8'h00,8'h00
    );
    // [5] SET_WAFER_ID
    // GUI_ITEM {"code":"SET_WAFER_ID","addr":4,"idle":70,"pay":[4,4]}
    send_packet( // SET_WAFER_ID
        70,               // idle bits
        10'b00_0000_0100, // Addr = 0x004
        3'b011,           // PSI  = 3
        7'b100_0010,      // CMD  = 0x42 SET
        "SET_WAFER_ID",
        3,                // 3 payload bytes
        8'h00, 8'h04, 8'h04,                    // PAY0=0x00(Sub-CMD) PAY1=0x04 PAY2=0x04
        8'h00,8'h00,8'h00,8'h00,8'h00
    );
    // [6] SET_WAFER_ID
    // GUI_ITEM {"code":"SET_WAFER_ID","addr":6,"idle":70,"pay":[6,6]}
    send_packet( // SET_WAFER_ID
        70,               // idle bits
        10'b00_0000_0110, // Addr = 0x006
        3'b011,           // PSI  = 3
        7'b100_0010,      // CMD  = 0x42 SET
        "SET_WAFER_ID",
        3,                // 3 payload bytes
        8'h00, 8'h06, 8'h06,                    // PAY0=0x00(Sub-CMD) PAY1=0x06 PAY2=0x06
        8'h00,8'h00,8'h00,8'h00,8'h00
    );
    // [7] READ_WAFER_ID
    // GUI_ITEM {"code":"READ_WAFER_ID","addr":6,"idle":270,"pay":[]}
    send_packet( // READ_WAFER_ID
        270,              // idle bits
        10'b00_0000_0110, // Addr = 0x006
        3'b001,           // PSI  = 1
        7'b100_0001,      // CMD  = 0x41 READ
        "READ_WAFER_ID",
        1,                // 1 payload bytes
        8'h00,                                  // PAY0=0x00(Sub-CMD)
        8'h00,8'h00,8'h00,8'h00,8'h00,8'h00,8'h00
    );
    // [8] READ_WAFER_ID
    // GUI_ITEM {"code":"READ_WAFER_ID","addr":3,"idle":270,"pay":[]}
    send_packet( // READ_WAFER_ID
        270,              // idle bits
        10'b00_0000_0011, // Addr = 0x003
        3'b001,           // PSI  = 1
        7'b100_0001,      // CMD  = 0x41 READ
        "READ_WAFER_ID",
        1,                // 1 payload bytes
        8'h00,                                  // PAY0=0x00(Sub-CMD)
        8'h00,8'h00,8'h00,8'h00,8'h00,8'h00,8'h00
    );
    // [9] READ_WAFER_ID
    // GUI_ITEM {"code":"READ_WAFER_ID","addr":4,"idle":270,"pay":[]}
    send_packet( // READ_WAFER_ID
        270,              // idle bits
        10'b00_0000_0100, // Addr = 0x004
        3'b001,           // PSI  = 1
        7'b100_0001,      // CMD  = 0x41 READ
        "READ_WAFER_ID",
        1,                // 1 payload bytes
        8'h00,                                  // PAY0=0x00(Sub-CMD)
        8'h00,8'h00,8'h00,8'h00,8'h00,8'h00,8'h00
    );
    // [10] SET_WAFER_ID
    // GUI_ITEM {"code":"SET_WAFER_ID","addr":1022,"idle":70,"pay":[68,69]}
    send_packet( // SET_WAFER_ID
        70,               // idle bits
        10'b11_1111_1110, // Addr = 0x3FE
        3'b011,           // PSI  = 3
        7'b100_0010,      // CMD  = 0x42 SET
        "SET_WAFER_ID",
        3,                // 3 payload bytes
        8'h00, 8'h44, 8'h45,                    // PAY0=0x00(Sub-CMD) PAY1=0x44 PAY2=0x45
        8'h00,8'h00,8'h00,8'h00,8'h00
    );
    // [11] READ_WAFER_ID
    // GUI_ITEM {"code":"READ_WAFER_ID","addr":3,"idle":270,"pay":[]}
    send_packet( // READ_WAFER_ID
        270,              // idle bits
        10'b00_0000_0011, // Addr = 0x003
        3'b001,           // PSI  = 1
        7'b100_0001,      // CMD  = 0x41 READ
        "READ_WAFER_ID",
        1,                // 1 payload bytes
        8'h00,                                  // PAY0=0x00(Sub-CMD)
        8'h00,8'h00,8'h00,8'h00,8'h00,8'h00,8'h00
    );
    // [12] NEW_STATUS
    // GUI_ITEM {"code":"NEW_STATUS","addr":1,"idle":104,"auto":true,"pay":[]}
    send_packet( // NEW_STATUS
        104,              // idle bits
        10'b00_0000_0001, // Addr = 0x001
        3'b001,           // PSI  = 1
        7'b100_0001,      // CMD  = 0x41 READ
        "NEW_STATUS",
        1,                // 1 payload bytes
        8'h62,                                  // PAY0=0x62(Sub-CMD)
        8'h00,8'h00,8'h00,8'h00,8'h00,8'h00,8'h00
    );
    // <<< PACKET_GUI_END
    

    $display("\n=== All %0d TX packets done, %0d DUT feedback packets seen ===",
             pkt_count, fb_pkt_count);
    repeat(90*HALF_BIT_ICLK*2) @(posedge ICLK);
    rm_summary;                   // [REGMODEL]
    $finish;
end

// ── Convenience wrapper tasks ─────────────────────────────────────────────────
task send_packet_nopay;
    input integer idle_bits;
    input [9:0]   addr;
    input [2:0]   psi;
    input [6:0]   cmd;
    input [8*32:1]  CMD_CODE;
    begin
        send_packet(idle_bits, addr, psi, cmd,CMD_CODE, 0,
                    8'h00,8'h00,8'h00,8'h00,8'h00,8'h00,8'h00,8'h00);
    end
endtask



    initial begin
    $fsdbDumpfile("dumpAI.fsdb");
    $fsdbDumpvars("+all");
    end

/*
task send_packet_1pay;
    input integer idle_bits;
    input [9:0]   addr; input [2:0] psi; input [6:0] cmd;
    input [7:0]   pay0;
    begin
        send_packet(idle_bits, addr, psi, cmd, 1,
                    pay0,8'h00,8'h00,8'h00,8'h00,8'h00,8'h00,8'h00);
    end
endtask

task send_packet_2pay;
    input integer idle_bits;
    input [9:0]   addr; input [2:0] psi; input [6:0] cmd;
    input [7:0]   pay0, pay1;
    begin
        send_packet(idle_bits, addr, psi, cmd, 2,
                    pay0,pay1,8'h00,8'h00,8'h00,8'h00,8'h00,8'h00);
    end
endtask

task send_packet_4pay;
    input integer idle_bits;
    input [9:0]   addr; input [2:0] psi; input [6:0] cmd;
    input [7:0]   pay0, pay1, pay2, pay3;
    begin
        send_packet(idle_bits, addr, psi, cmd, 4,
                    pay0,pay1,pay2,pay3,8'h00,8'h00,8'h00,8'h00);
    end
endtask

task send_packet_8pay;
    input integer idle_bits;
    input [9:0]   addr; input [2:0] psi; input [6:0] cmd;
    input [7:0]   pay0,pay1,pay2,pay3,pay4,pay5,pay6,pay7;
    begin
        send_packet(idle_bits, addr, psi, cmd, 8,
                    pay0,pay1,pay2,pay3,pay4,pay5,pay6,pay7);
    end
endtask
*/
endmodule
/*
ucli% force manchester_packet_gen.u_OSPIC\[1\].u_OSP.u_ANALOG_IO_TOP.uANALOG_TOP.TRIM_OSC\[0\] 1'b1
ucli% force manchester_packet_gen.u_OSPIC\[2\].u_OSP.u_ANALOG_IO_TOP.uANALOG_TOP.TRIM_OSC\[0\] 1'b1
ucli% force manchester_packet_gen.u_OSPIC\[3\].u_OSP.u_ANALOG_IO_TOP.uANALOG_TOP.TRIM_OSC\[0\] 1'b1
ucli% force manchester_packet_gen.u_OSPIC\[4\].u_OSP.u_ANALOG_IO_TOP.uANALOG_TOP.TRIM_OSC\[0\] 1'b1
ucli% force manchester_packet_gen.u_OSPIC\[5\].u_OSP.u_ANALOG_IO_TOP.uANALOG_TOP.TRIM_OSC\[0\] 1'b1
ucli% force manchester_packet_gen.u_OSPIC\[6\].u_OSP.u_ANALOG_IO_TOP.uANALOG_TOP.TRIM_OSC\[0\] 1'b1
ucli% force manchester_packet_gen.u_OSPIC\[7\].u_OSP.u_ANALOG_IO_TOP.uANALOG_TOP.TRIM_OSC\[0\] 1'b1
ucli% force manchester_packet_gen.u_OSPIC\[8\].u_OSP.u_ANALOG_IO_TOP.uANALOG_TOP.TRIM_OSC\[0\] 1'b1
ucli% force manchester_packet_gen.u_OSPIC\[9\].u_OSP.u_ANALOG_IO_TOP.uANALOG_TOP.TRIM_OSC\[0\] 1'b1
ucli% force manchester_packet_gen.u_OSPIC\[10\].u_OSP.u_ANALOG_IO_TOP.uANALOG_TOP.TRIM_OSC\[0\] 1'b1
ucli% run
*/

