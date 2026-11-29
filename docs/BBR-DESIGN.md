# BBRv1 aggressive probing + Pixie loss-compensation design

## Goal

Linux Aggressive Kernel keeps BBRv1's delivery-bandwidth and min-RTT model while optimizing for **throughput-first, stall-resistant** performance on high-RTT, lossy, and cross-border VPS paths:

- Preserves full aggressive evening loss compensation (`up to 1.50x` Cruise Pixie, `1.50x` ProbeBW, non-throttling normal SACK recovery) so cross-border links keep high throughput under 5%–30% packet loss.
- Eliminates steady-state `rwnd` / HTTP/2-window Probe deadlocks without slowing reused-connection ramp-up: Probe persists while `bbr_max_bw` genuinely grows (`> 6.25%` per RTT, up to an `8 * min_rtt` ceiling) and exits at `1.5 * min_rtt` once bandwidth plateaus for `>= 2` RTTs (without being fooled by constant-rate `minmax` timestamp refreshes).
- Prevents post-RTO and cliff-edge collapse death spirals (`TCPLostRetransmit` → cascading RTOs) via `TCP_CA_Loss` Pixie reset + short 8-RTT cooldown (preserved across `app_limited` idle restarts), pure `0.625x` Drain under standing queues, and emergency-only RTT/loss guards.
- Eliminates periodic `PROBE_RTT` throughput collapses and tail-loss RTOs with a `0.5 * BDP` target window.
- Removes per-ACK division overhead via an O(1) cached Pixie gain inside `struct bbr`, exposes live `/sys/module/tcp_bbr/parameters/` tuning knobs, and enables built-in `CONFIG_INET_TCP_DIAG` for full `ss -tin` BBR telemetry.
- Raises `sch_fq` default per-band (`16384`) and per-flow (`512`) packet limits plus hash buckets (`4096`) so non-TSO, tunnel, WireGuard, QUIC, and retransmit bursts avoid local `flows_plimit` drops without allowing excessive single-flow queuing.

The congestion-control name remains `bbr`, and `fq` pacing remains the default qdisc.

## Aggressive probing and drain symmetry

```text
STARTUP growth threshold       = 1.125 (9/8)
STARTUP no-growth confirmation = 3 RTTs
ProbeBW gains                  = 1.50, 0.625, 1, 1, 1, 1, 1, 1
ProbeBW Probe duration guard   = 1.5 * min_rtt on plateau (up to 8 * min_rtt while bw grows > 6.25%)
PROBE_RTT target cwnd          = max(0.5 * raw_BDP, 4)
PROBE_RTT min_rtt window       = 15 seconds
```

- **STARTUP**: lowers the significant-growth threshold from `1.25` to `1.125` while keeping three confirmation rounds. Pixie is **not** stacked on top of `bbr_high_gain (2.885x)`, avoiding `4.33x` cold-start queue explosions.
- **ProbeBW**: probes at `1.50x` (staying in Probe continuously while `bbr_max_bw` genuinely grows `> 6.25%` with no loss and no standing queue — BBRv2/v3 `ProbeBW:UP` style — so reused or early-exited connections ramp rapidly up to the `8 * min_rtt` ceiling instead of waiting for multiple 8-RTT cycles, while applying the `1.5 * min_rtt` short timeout and inflight exit immediately once bandwidth plateaus or a standing queue is detected) and drains at `0.625x (5/8)` for up to 1 RTT, followed by six `1.0x` cruise RTTs.
- **PROBE_RTT**: borrows BBRv2/v3's `max(0.5 * raw_BDP, 4)` target window (without Pixie inflation on `cwnd` or `pacing_rate`) across a 15-second `min_rtt` window.

## Core loss-compensation formula and phase caps

```text
raw_loss_gain = 1 / (1 - p)    (sample-weighted Q11 loss ratio across up to 4 ProbeBW RTTs)
pixie_gain    = clamp(raw_loss_gain, 1.0, pixie_max_gain_pct / 100)  [default 1.50]
```

Phase-decoupled actuation prevents multiplicative gain blow-ups while keeping full Cruise aggression:

| BBR Mode / Phase | Effective Pacing Gain | Effective Cwnd Gain |
| :--- | :--- | :--- |
| `BBR_STARTUP` | `2.885x` (no Pixie) | `2.885x` (no Pixie) |
| `BBR_DRAIN` | `0.347x` (no Pixie) | `2.885x` (no Pixie) |
| `BBR_PROBE_BW` Probe | `min(1.50 * pixie, 1.75x)` (`1.00x` during cooldown) | `min(2.00 * pixie, 2.50x)` |
| `BBR_PROBE_BW` Drain (standing queue) | `0.625x` (pure drain, no Pixie) | `min(2.00 * pixie, 2.50x)` |
| `BBR_PROBE_BW` Drain (clean random loss) | `0.625 * pixie` (`<= 0.9375x`, `1.00x` during cooldown) | `min(2.00 * pixie, 2.50x)` |
| `BBR_PROBE_BW` Cruise | `1.00 * pixie` (`<= 1.50x`) | `min(2.00 * pixie, 2.50x)` |
| `BBR_PROBE_RTT` | `1.00x` (no Pixie) | `max(0.5 * raw_BDP, 4)` |

## Queue-aware drain and RTO / collapse protection

`bbr_bdp()` is split into `bbr_bdp_raw()` (un-compensated model BDP) and `bbr_bdp()` (phase-capped actuation target):

- `bbr_check_drain()` always exits `BBR_DRAIN` against `bbr_inflight_raw(bw, 1.0)`.
- `bbr_has_standing_queue()` checks `srtt > 1.125 * min_rtt`:
  - When standing queue is present, `ProbeBW` Drain drops Pixie completely to run at pure `0.625x` until `inflight <= raw_BDP` (or 1 full `min_rtt`), actually clearing queue buildup before the next 6 Cruise RTTs.
  - When no standing queue is present (clean random-loss path), Drain exits early at the compensated `1.0 * wire_BDP` target so pure random-loss throughput is never wasted.
- **Normal `TCP_CA_Recovery` stays unthrottled** (no `packet_conservation`), preserving full evening throughput under 5%–30% loss.
- **RTO (`TCP_CA_Loss`) survival cooldown**: entering `TCP_CA_Loss` immediately resets Pixie history, enters an 8-RTT cooldown (`pixie_cooldown:4` inside existing `struct bbr` unused bitfield space; zero struct growth) that ticks down per RTT across modes, survives `app_limited` idle restarts, pauses Probe spikes (and unqueued Drain dips) at `1.0x`, and enforces `cwnd -= rs->losses` during active `TCP_CA_Loss` recovery to break cascading RTO spirals.
- **Emergency-only cliff guards**: normal evening RTT jitter and 5%–35% loss never trip these guards; only extreme collapse (`srtt >= 2.0 * min_rtt` or single-round loss `>= 40%`) temporarily pauses/cools down Pixie until the spike clears.

## Runtime tuning parameters (`/sys/module/tcp_bbr/parameters/`)

Even with `CONFIG_TCP_CONG_BBR=y`, Linux exposes `module_param` controls live without rebooting:

| Parameter | Default | Range / Behavior |
| :--- | :--- | :--- |
| `pixie_enable` | `1` | `0` = pure aggressive BBR (no Pixie), `1` = Pixie enabled |
| `pixie_max_gain_pct` | `150` | Max Cruise Pixie gain % (`[100..150]`) |
| `pixie_probe_max_gain_pct` | `175` | Max combined ProbeBW Probe gain % (`[125..187]`) |
| `pixie_cwnd_max_gain_pct` | `250` | Max combined ProbeBW cwnd gain % (`[200..250]`) |
| `pixie_rto_cooldown_rtts` | `8` | RTTs to cool down after RTO (`[0..15]`) |
| `pixie_emergency_rtt_pct` | `200` | Pause Pixie when `srtt >= pct% * min_rtt` (`0` = off) |
| `pixie_emergency_loss_pct` | `40` | Reset Pixie & cool down when round loss `>= pct%` (`0` = off) |

## Adaptive weighted Q11 feedback window, deadband, and O(1) hot path

- **Mode isolation**: only completed `BBR_PROBE_BW` rounds outside cooldown update the 4-RTT history. `STARTUP`/`DRAIN` queue overflows, `PROBE_RTT` low-flight rounds, and post-RTO recovery rounds cannot pollute the model.
- **Undersized-round accumulation**: rounds with fewer than `BBR_PIXIE_MIN_SAMPLES (32)` packets are kept in the accumulator across RTTs until 32 packets arrive, preventing single-packet noise from evicting loaded rounds while still allowing sparse non-idle streams to age out stale loss history.
- **Sample-weighted Q11 precision + 0.5% deadband**: each 16-bit slot packs a valid bit (bit 15), a 4-bit capped sample weight (`total / 32` clamped to `[1..15]`, capping per-round influence at 480 packets), and an 11-bit Q11 loss fraction (`1/2048 ≈ 0.049%` resolution). Loss ratios below `0.5%` (`lost * 200 < total`) are recorded as clean (`0`) with their real sample weight, preventing tiny 32-packet bursts from distorting 3 loaded clean rounds.
- **Fast entry / slow exit**: enters after 1 completed `ProbeBW` round above the 0.5% deadband; exits only after 4 consecutive completed rounds remain below the deadband.
- **O(1) cached hot path**: `struct bbr` packs `pixie_gain_cached:10`, `pixie_cooldown:4`, and `bw_growth_rtts:2` inside existing unused bitfield space (zero `struct bbr` size growth, still within `ICSK_CA_PRIV_SIZE`). `pixie_gain_cached` is recomputed once per completed RTT; per-ACK `bbr_pixie_gain()` performs zero loops and zero runtime divisions.

## High-BDP `sch_fq` defaults

`scripts/apply-fq-tuning.py` tunes `net/sched/sch_fq.c` defaults so `net.core.default_qdisc = fq` avoids local `flows_plimit` drops on high-BDP and tunnel traffic without permitting excessive single-flow queuing:

```text
sch->limit      = 16384  (per priority band; stock: 10000)
q->flow_plimit  = 512    (per flow skbs; stock: 100)
q->fq_trees_log = ilog2(4096) (stock: ilog2(1024))
```

Runtime `tc qdisc change` overrides continue to work normally.

## Source, toolchain, and build model

The project tracks the latest kernel.org stable release and verifies the downloaded tarball against a kernel.org maintainer signature. `scripts/apply-aggressive-bbr.py` transforms `net/ipv4/tcp_bbr.c` and `scripts/apply-fq-tuning.py` transforms `net/sched/sch_fq.c`, rejecting unexpected source layouts.

Release kernels are built on amd64 and arm64 with **Clang + ThinLTO (`LLVM=1`, `CONFIG_LTO_CLANG_THIN=y`)**, `CONFIG_PREEMPT_LAZY=y` + `CONFIG_PREEMPT_DYNAMIC=y`, `CONFIG_HZ_250=y`, built-in `CONFIG_INET_DIAG` / `CONFIG_INET_TCP_DIAG` / `CONFIG_INET_UDP_DIAG`, Netfilter Flowtable offload, TPROXY/policy routing, kTLS, WireGuard, hardware crypto acceleration, and trimmed cloud VPS drivers. CI also compiles `tcp_bbr.o` and `sch_fq.o` with GCC to enforce dual-compiler cleanliness.

## Network experiment matrix

`tests/bench-netem.sh` provides a reproducible Linux `netns` + `veth` + `tc netem` + `tbf` + `iperf3` benchmark harness covering clean high-BDP links, random-loss cross-border links (2% / 5% / 15%), shallow-buffer congestion links (`0.5 BDP` `tbf`), and mixed evening-peak paths with competing flows.