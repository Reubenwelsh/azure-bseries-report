# b-series-report.ps1 - CPU credits, disk caps and memory for every B-series VM you can see (all subscriptions)
# Usage:  powershell -ExecutionPolicy Bypass -File .\b-series-report.ps1 -Days 30
param([int]$Days = 30)

$now   = (Get-Date).ToUniversalTime()
$start = $now.AddDays(-$Days).ToString("yyyy-MM-ddTHH:mm:ssZ")
$end   = $now.ToString("yyyy-MM-ddTHH:mm:ssZ")   # MUST be set: without it az only returns 1 hour after start

# CPU baseline as % of the whole VM (= what the "Percentage CPU" metric shows)
$baseline = @{
  'Standard_B1ls' = 5;   'Standard_B1s'  = 10;  'Standard_B1ms' = 20
  'Standard_B2s'  = 20;  'Standard_B2ms' = 30;  'Standard_B4ms' = 22.5
  'Standard_B8ms' = 16.9; 'Standard_B12ms' = 16.9; 'Standard_B16ms' = 16.9; 'Standard_B20ms' = 16.9
}
function Get-Baseline($size) {
  if ($baseline.ContainsKey($size)) { return $baseline[$size] }
  if ($size -like '*ts_v2') { return 10 }   # Bsv2/Basv2/Bpsv2 values approximate - verify against docs
  if ($size -like '*ls_v2') { return 30 }
  if ($size -like '*s_v2')  { return 40 }
  return $null
}

# RAM in GB per size (to turn "Available Memory Bytes" into % free)
$memGB = @{
  'Standard_B1ls' = 0.5; 'Standard_B1s' = 1;  'Standard_B1ms' = 2;  'Standard_B2s' = 4;  'Standard_B2ms' = 8
  'Standard_B4ms' = 16;  'Standard_B8ms' = 32; 'Standard_B12ms' = 48; 'Standard_B16ms' = 64; 'Standard_B20ms' = 80
  # v2: Bsv2 / Basv2 / Bpsv2 share RAM per size name (a/p stripped below)
  'Standard_B2ts_v2' = 1;  'Standard_B2ls_v2' = 4;  'Standard_B2s_v2' = 8
  'Standard_B4ls_v2' = 8;  'Standard_B4s_v2'  = 16; 'Standard_B8ls_v2' = 16; 'Standard_B8s_v2' = 32
  'Standard_B16ls_v2' = 32; 'Standard_B16s_v2' = 64; 'Standard_B32ls_v2' = 64; 'Standard_B32s_v2' = 128
}
function Get-MemGB($size) {
  if ($memGB.ContainsKey($size)) { return $memGB[$size] }
  $norm = $size -replace '^(Standard_B\d+)[ap]', '$1'     # B2as_v2 -> B2s_v2, B2pls_v2 -> B2ls_v2
  if ($memGB.ContainsKey($norm)) { return $memGB[$norm] }
  return $null
}

# Helpers
function Get-Series($m, $name, $agg) {
  @($m.value | Where-Object { $_.name.value -eq $name } | ForEach-Object { $_.timeseries } |
    ForEach-Object { $_.data } | Where-Object { $null -ne $_.$agg } | ForEach-Object { [double]$_.$agg })
}
function Get-P95($a) { if ($a.Count -eq 0) { return $null }; $s = @($a | Sort-Object); [math]::Round($s[[math]::Floor($s.Count * 0.95)], 1) }
function Get-Avg($a) { if ($a.Count -eq 0) { return $null }; [math]::Round(($a | Measure-Object -Average).Average, 1) }
function Get-Max($a) { if ($a.Count -eq 0) { return $null }; [math]::Round(($a | Measure-Object -Maximum).Maximum, 1) }
function Get-Min($a) { if ($a.Count -eq 0) { return $null }; [math]::Round(($a | Measure-Object -Minimum).Minimum, 1) }

# Keep the KQL on ONE line - az.cmd on Windows cuts arguments at newlines
$q = "Resources | where type =~ 'microsoft.compute/virtualmachines' | extend size = tostring(properties.hardwareProfile.vmSize) | where size startswith 'Standard_B' | extend power = tostring(properties.extended.instanceView.powerState.code) | join kind=leftouter (ResourceContainers | where type =~ 'microsoft.resources/subscriptions' | project subscriptionId, sub=name) on subscriptionId | project id, name, resourceGroup, sub, size, power"

$vms = ((az graph query --first 1000 -q $q -o json) -join "`n" | ConvertFrom-Json).data
Write-Host "Found $($vms.Count) B-series VMs. Pulling $Days days of metrics..."

$metrics = @("Percentage CPU", "CPU Credits Remaining",
             "VM Uncached IOPS Consumed Percentage", "VM Uncached Bandwidth Consumed Percentage",
             "Available Memory Bytes")

$i = 0
$rows = foreach ($vm in $vms) {
  $i++
  Write-Progress -Activity "B-series report" -Status "$($vm.name) ($i/$($vms.Count))" -PercentComplete ($i / $vms.Count * 100)

  $raw = az monitor metrics list --resource $vm.id --metric $metrics `
           --start-time $start --end-time $end --interval PT1H --aggregation Average Minimum Maximum -o json 2>$null
  $m = if ($raw) { ($raw -join "`n") | ConvertFrom-Json } else { $null }

  $cpu = @(); $cred = @(); $iopsAvg = @(); $iopsMax = @(); $bwAvg = @(); $bwMax = @(); $memMin = @()
  if ($m) {
    $cpu     = Get-Series $m 'Percentage CPU' 'average'
    $cred    = Get-Series $m 'CPU Credits Remaining' 'minimum'
    $iopsAvg = Get-Series $m 'VM Uncached IOPS Consumed Percentage' 'average'
    $iopsMax = Get-Series $m 'VM Uncached IOPS Consumed Percentage' 'maximum'
    $bwAvg   = Get-Series $m 'VM Uncached Bandwidth Consumed Percentage' 'average'
    $bwMax   = Get-Series $m 'VM Uncached Bandwidth Consumed Percentage' 'maximum'
    $memMin  = Get-Series $m 'Available Memory Bytes' 'minimum'
  }

  $base = Get-Baseline $vm.size
  $ram  = Get-MemGB $vm.size

  $avg = Get-Avg $cpu; $p95 = Get-P95 $cpu; $max = Get-Max $cpu; $minCred = Get-Min $cred
  $iopsP95 = Get-P95 $iopsAvg; $iopsPeak = Get-Max $iopsMax
  $bwP95   = Get-P95 $bwAvg;   $bwPeak   = Get-Max $bwMax
  $minFreeMemPct = $null
  if ($memMin.Count -and $ram) {
    $minFreeMemPct = [math]::Round(((Get-Min $memMin) / ($ram * 1GB)) * 100, 1)
  }

  # --- CPU verdict ---
  if ($cpu.Count -eq 0) {
    $verdict = 'NO DATA (stopped / no access?)'
  } elseif ($null -ne $minCred -and $minCred -lt 5) { $verdict = 'BAD - credits hit zero' }
  elseif ($null -eq $base)                          { $verdict = 'CHECK - unknown baseline' }
  elseif ($avg -gt $base)                           { $verdict = 'BAD - avg above baseline' }
  elseif ($avg -gt $base * 0.7)                     { $verdict = 'WATCH - close to baseline' }
  elseif ($p95 -gt $base)                           { $verdict = 'GOOD - bursty, B fits' }
  else                                              { $verdict = 'GOOD - mostly idle (maybe downsize)' }

  # --- Disk / memory flags ---
  $flags = @()
  if (($null -ne $iopsP95 -and $iopsP95 -ge 80) -or ($null -ne $bwP95 -and $bwP95 -ge 80)) { $flags += 'DISK-BOUND' }
  elseif (($null -ne $iopsPeak -and $iopsPeak -ge 95) -or ($null -ne $bwPeak -and $bwPeak -ge 95)) { $flags += 'DISK-SPIKES' }
  if ($null -ne $minFreeMemPct -and $minFreeMemPct -lt 10) { $flags += 'LOW-MEMORY' }

  [pscustomobject]@{
    VM = $vm.name; Subscription = $vm.sub; ResourceGroup = $vm.resourceGroup; Size = $vm.size
    Power = ($vm.power -replace 'PowerState/', '')
    AvgCPU = $avg; P95CPU = $p95; MaxCPU = $max; Baseline = $base; MinCredits = $minCred
    DiskIOPSp95 = $iopsP95; DiskIOPSPeak = $iopsPeak; DiskMBpsP95 = $bwP95; DiskMBpsPeak = $bwPeak
    RamGB = $ram; MinFreeMemPct = $minFreeMemPct
    Verdict = $verdict; Flags = ($flags -join ' ')
  }
}

$csv = Join-Path (Get-Location) "b-series-report.csv"
$sorted = $rows | Sort-Object Verdict, Subscription, VM
$sorted | Export-Csv $csv -NoTypeInformation -Encoding UTF8
$sorted | Format-Table VM, Subscription, Size, AvgCPU, Baseline, MinCredits, DiskIOPSp95, DiskMBpsP95, MinFreeMemPct, Verdict, Flags -AutoSize
Write-Host "Saved: $csv"
Write-Host "Disk columns = % of the VM size's uncached cap. MinFreeMemPct = lowest free RAM seen in any hour."
