# KeeLoq 使用指南（HCS30x 跳码遥控 / RKE）

> 模块：`zzig.keeloq`（Zig） · `dhrust::keeloq`（Rust，逐位一致）
> 源码：[`src/crypto/keeloq.zig`](../src/crypto/keeloq.zig)

## 1. 这是什么

KeeLoq 是 Microchip 用于**滚动码遥控**（HCS30x 系列：车库门、卷帘门、汽车 RKE）的分组密码：

- **64 位密钥** + **528 轮** 非线性反馈移位寄存器；
- 每轮取 5 个状态位组成 0..31 的索引，查 32 位真值表 `0x3A5C742E`（`NLF_TABLE`）；
- 轮密钥按 `key[轮次 % 64]` 循环使用。

本模块提供**两种字长口径**（同一算法，状态寄存器宽度不同，**结果不通用**）：

| 口径 | 函数 | 用途 |
|---|---|---|
| 64 位分组 | `encrypt64` / `decrypt64` | 学术口径的标准 KeeLoq 分组密码 |
| 32 位跳码 | `encrypt32` / `decrypt32` | HCS30x 报文里的 hop code（与真实遥控器一致） |

> 对齐参考：Flipper Zero `lib/subghz/protocols/keeloq_common.c`
> （`subghz_protocol_keeloq_common_encrypt/decrypt`，生产设备在用的实现）。

纯函数、零分配、纯位运算，528 轮在嵌入式上也只占很少时间。

## 2. 32 位跳码（最常用）

HCS30x 的 32 位明文通常是：

```text
hop = 按键(4 bit) << 28 | (序列号 & 0x3FF) << 16 | 计数器(16 bit)
```

```zig
const std = @import("std");
const keeloq = @import("zzig").keeloq;

// 厂商/遥控器密钥（64 位）——注意：密钥属于凭据，不要写进源码或日志
const key: u64 = 0x5CECA28E550F5971;

pub fn main() !void {
    const btn: u32 = 0x1; // 按键 4 bit
    const serial: u32 = 0x2AB; // 序列号（HCS300 取低 10 位）
    const count: u32 = 0x0001; // 计数器 16 bit
    const fix: u32 = (btn << 28) | ((serial & 0x3FF) << 16) | count;

    const hop = keeloq.encrypt32(fix, key); // 发给接收端
    const back = keeloq.decrypt32(hop, key); // 接收端还原
    std.debug.print("fix=0x{X:0>8} hop=0x{X:0>8} back=0x{X:0>8}\n", .{ fix, hop, back });
    std.debug.assert(back == fix);
}
```

Rust：

```rust
use dhrust::keeloq;

const KEY: u64 = 0x5CECA28E550F5971;

fn main() {
    let btn: u32 = 0x1;
    let serial: u32 = 0x2AB; // HCS300 取低 10 位
    let count: u32 = 0x0001;
    let fix = (btn << 28) | ((serial & 0x3FF) << 16) | count;

    let hop = keeloq::encrypt32(fix, KEY);
    let back = keeloq::decrypt32(hop, KEY);
    assert_eq!(back, fix);
    println!("hop=0x{hop:08X}");
}
```

接收端一般校验：解密后 `按键 == 原按键`、`序列号低 8/10 位 == 原序列号`、`计数器 > 上次值`（防重放）。

## 3. 64 位分组

```zig
const c = keeloq.encrypt64(0x0123456789ABCDEF, key);
const p = keeloq.decrypt64(c, key); // p == 0x0123456789ABCDEF
```

## 4. 配对（Learning）：厂商密钥 → 遥控器密钥

有些系统不直接把遥控器密钥下发，而是让接收端用**厂商密钥 + 序列号**推导：

```zig
// Normal Learning：序列号低 28 位 → 64 位遥控器密钥
const man_key = keeloq.normalLearning(0x0A0B0C0D, manufacturer_key);

// Secure Learning：序列号 + 随机种子 → 64 位遥控器密钥
const man_key2 = keeloq.secureLearning(0x0A0B0C0D, 0x11223344, manufacturer_key);
```

Rust 同名函数为 `normal_learning` / `secure_learning`。序列号超出 28 位的高位会被忽略。

## 5. 基准向量（跨语言对拍用）

密钥 `0x5CECA28E550F5971`：

| 输入 | 输出 |
|---|---|
| `encrypt64(0x0000000000000000)` | `0xF76F9B821CB7371A` |
| `encrypt64(0x0123456789ABCDEF)` | `0xFBC320B6B40169C4` |
| `encrypt32(0x00000000)` | `0xFC944CD9` |
| `encrypt32(0x12345678)` | `0x289CF474` |
| `normalLearning(0x0A0B0C0D)` | `0xB1C39B834B7AD419` |
| `secureLearning(0x0A0B0C0D, 0x11223344)` | `0x1079078F07149FB9` |

另有两个**不动点**可作快速自检：全 0 密钥 + 全 0 块 → 0；全 1 密钥 + 全 1 块 → 全 1。

## 6. 口径与坑（务必看）

1. **32 位与 64 位结果不通用**：32 位口径的回馈位落在 bit31，且状态被限制在 32 位内；
   用 64 位口径加密 32 位跳码会得到完全不同的值（Rust 内部靠 `& 0xFFFF_FFFF` 掩码保持字长）。
2. **解密逆轮的 bit16 对应位恒为 bit15**（右移 1 位后的落点），与字长无关——
   按 `字长-16` 写会在 64 位口径下算错（实现过程中踩过，测试里有互逆用例守着）。
3. **密钥是凭据**：不要写死在源码、日志或面板回显里；按项目约定走配置/密钥管理。
4. **计数器的防重放校验在调用方**：本模块只做密码学原语，不管滚动窗口。

## 7. 测试

```bash
# Zig：单模块
zig test src/crypto/keeloq.zig
# Rust：单模块
cargo test --lib keeloq
```

两侧用例：互逆（64/32 位）、基准向量、NLF 位序、学习向量、序列号截断。

## 8. 防重放（必读）：`RollingCodeVerifier`

KeeLoq 只保证「码不可伪造」，**不保证「同一个码不能再用第二次」**——抓到一次空中码原样重放就能开门。
接收端必须为每台遥控器维护计数器状态，这就是 `rolling`（Zig）/ `rolling_code`（Rust）模块：

```zig
const rolling = @import("zzig").rolling;

var v = rolling.Verifier.init(.{ .window = 16, .max_fails = 5, .lock_secs = 60 });
// 断电重启后必须恢复（否则「首帧即信任」会被重放利用；建议连 `seen` 位图一起持久化）
// v = rolling.Verifier.restoreWith(.{ .window = 16 }, persisted_last_counter);

const plain = keeloq.decrypt32(hop_from_air, device_key);
switch (v.verify(@truncate(plain), unix_now)) {
    .accepted => try openDoor(),
    .replayed, .out_of_window => try audit("可疑遥控码"),
    .locked => {}, // 连续失败过多，静默丢弃
}
```

Rust 同名能力：`dhrust::rolling_code::{Verifier, Config, Decision}`，
方法为 `new` / `restore` / `restore_with` / `verify` / `last_accepted` / `is_locked`。

| 结论 | 含义 | 处理 |
|---|---|---|
| `accepted` | 前跳（距离 ≤ `window`），或窗口内**从未出现过**的迟到码 | 执行动作；前跳会推进 `last`，迟到码不推进 |
| `replayed` | 同一个码第二次到达（含等于 `last`） | 拒绝 + 审计（疑似重放） |
| `out_of_window` | 落后超过窗口，或前跳超过窗口 | 拒绝 + 审计（疑似暴力试码） |
| `locked` | 连续失败达到 `max_fails`，处于锁定期 | 忽略；到 `lock_secs` 自动解除（失败计数同时清零） |

要点：

- `window` 建议 16~32（实现会夹到 1..32）：窗口越大越宽容，也越容易被重放利用。
- 计数器按**模 2^16** 计算距离，HCS30x 的 16 位环绕天然支持（`65530 → 5` 记为前进 11）。
- 状态必须**持久化**：至少存 `last`，重启用 `restore`；要求更严时把 `seen` 位图一并存。
- **挡不住真克隆**：密钥 + 计数器状态被完整复制时，攻击者生成的码与真遥控器完全一致，
  密码学上无法区分。要解决只能换双向**挑战-应答**（nonce + MAC，抓到也无法复用）、
  加 AEAD/MAC 封装、或把密钥放进 MCU 受保护区并做抗侧信道实现。

## 9. HCS30x 载荷层（`hcs30x`）

把「空中明文 + 跳码」这一层的字段拆开/合上。字段语义已核实（对齐 Flipper Zero 的 KeeLoq 解码口径）：

| 部分 | 位宽 | 含义 |
|---|---|---|
| `Fix`（明文，32 位） | 4 + 28 | `按键 << 28 | 序列号低 28 位` |
| `HopPlain`（跳码明文） | 4 + 10 + 16 | `按键 << 28 | 判别位 << 16 | 计数器` |
| `hop`（32 位密文） | 32 | `encrypt32(HopPlain.plainBits, 设备密钥)` |

```zig
const hcs = @import("zzig").hcs30x;

const fix = hcs.Fix{ .button = 1, .serial = 0x2AB };
const plain = hcs.HopPlain{ .button = fix.button, .serial_low = @truncate(fix.serial), .counter = 7 };
const hop = plain.encode(device_key);

// 接收端
const got = hcs.HopPlain.decode(hop, device_key);
if (hcs.serialMatches(fix, got)) _ = verifier.verify(got.counter, unix_now);
```

Rust：`dhrust::hcs30x::{Fix, HopPlain, Frame, serial_matches}`；`Frame` 提供 `word64()` / `from_word64()`
（64 位组合字 `fix << 32 | hop`，与 Flipper 一致）。

- `serialMatches` 同时支持 10 位（HCS300/301）与 8 位（HCS200 兼容）判别位，判别位为 0 也算匹配。
- **不包含**：23 位前导、10 位同步头、PWM（te / 2te）或 Manchester 编码，以及 66 位数据段
  （含 VLOW / RPT）的**位序**——这些随遥控器型号与接收芯片/波形而异，必须实测后再叠加。
  其中 PWM 脉冲编解码已单独实现（见 §10）；Manchester 与 66 位 VLOW / RPT 位序仍待实测。

## 10. PWM 脉冲层（`hcs30x.pwm`）

把 64 位组合字（`fix << 32 | hop`）与**脉冲序列**互转。规则来自 Flipper Zero 的 KeeLoq 收发实现：

| 项 | 规则 |
|---|---|
| 前导 | 至少 3 组 `(短高, 短低)`（参考实现发 11 组） |
| 同步 | `短高` + `10 × 短低` |
| 位 1 | `短高 + 长低` |
| 位 0 | `长高 + 短低` |
| 位序 | 组合字的 **bit0 先发**（LSB first） |
| 默认时基 | 短 400 µs / 长 800 µs / 容差 ±140 µs（`Timings` 可调） |

```zig
const pwm = @import("zzig").hcs30x.pwm;

const enc = pwm.encode(frame.word64(), .{}); // Encoded{ pulses, len }
const got = pwm.decode(enc.pulses[0..enc.len], .{}); // ?Decoded{ word, bits }
```

Rust：`dhrust::hcs30x::pwm::{Timings, Pulse, encode, encode_into, decode, MAX_PULSES}`。

- 只做「脉冲序列 ⇄ 64 位字」，**不做**无线电解调 / AGC；Manchester 变体未实现。
- 不同遥控器的时基/容差不同（常见 400/800，也有 250/500、500/1000），用 `Timings` 调；
  先用实采波形确认短/长时长与位极性，再决定是否需要反相位解码。
