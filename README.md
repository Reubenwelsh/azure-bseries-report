# Azure B-series (burstable) VM report

PowerShell script that scans **every B-series VM** in all subscriptions you can read and tells you which ones are a good or bad fit for burstable sizes.

For each VM it pulls hourly Azure Monitor metrics (no agent needed) over the last N days:

| Metric | Used for |
|---|---|
| Percentage CPU | Avg / P95 / Max vs. the size's CPU baseline |
| CPU Credits Remaining | Did the VM run out of credits (throttled)? |
| VM Uncached IOPS / Bandwidth Consumed Percentage | Is the VM hitting its disk cap? |
| Available Memory Bytes | Lowest free RAM seen |

## Requirements

- Azure CLI, logged in (`az login`) with Reader / Monitoring Reader on the subscriptions
- Resource Graph extension: `az extension add --name resource-graph`
- Windows PowerShell 5.1 or PowerShell 7

## Usage

```powershell
powershell -ExecutionPolicy Bypass -File .\b-series-report.ps1 -Days 30
```

Prints a table and writes `b-series-report.csv` in the current folder.

## Verdicts

| Verdict | Meaning |
|---|---|
| BAD - credits hit zero | VM was throttled at some point → move to D/E-series |
| BAD - avg above baseline | Drains credits over time → move to D/E-series |
| WATCH - close to baseline | Avg > 70% of baseline |
| GOOD - bursty, B fits | Low average, short spikes |
| GOOD - mostly idle | Consider a smaller size |
| NO DATA | VM stopped during the period, or no access |

Flags: `DISK-BOUND` (P95 disk use ≥ 80% of the VM cap), `DISK-SPIKES` (peaks ≥ 95%), `LOW-MEMORY` (< 10% free).

## CPU baselines (% of whole VM)

| Size | Baseline |
|---|---|
| B1ls / B1s / B1ms | 5 / 10 / 20 % |
| B2s / B2ms | 20 / 30 % |
| B4ms | 22.5 % |
| B8ms – B20ms | 16.9 % |
| Bsv2/Basv2 `s` / `ls` / `ts` | 40 / 30 / ~10 % (verify) |

## Notes

- Keep the Resource Graph query on one line: `az.cmd` on Windows truncates arguments at newlines.
- `--end-time` must be set on `az monitor metrics list`, otherwise only one hour after `--start-time` is returned.
