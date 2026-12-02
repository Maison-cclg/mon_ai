param(
    [string[]]$Backends = @('cpu', 'hip', 'vulkan'),
    [int[]]$CtxSizes = @(32768, 65536, 131072)
)
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot\lib\Bonsai.psm1" -Force

$cfg = Get-BonsaiConfig
$root = Get-BonsaiRoot
$csv = Join-Path $root 'bench\results.csv'
New-Item -ItemType Directory -Force (Split-Path $csv) | Out-Null
$totalMB = Get-GpuTotalMB

$lines = 1..150 | ForEach-Object { "def f_$_(x): return x * $_ + 1" }
$prompt = ($lines -join "`n") + "`n`nResume en une phrase ce que font ces fonctions."

function Fmt($v) { "$([math]::Round([double]$v, 1))" }

foreach ($b in $Backends) {
    if (-not (Test-Path (Get-BackendExe -Backend $b))) { Write-Host "Ignore $b : non compile"; continue }
    foreach ($ctx in $CtxSizes) {
        $logDir = Join-Path $root "build\$b\logs"
        $before = Get-GpuMemoryMB
        $row = [ordered]@{
            date = (Get-Date -Format 's'); tag = $cfg.fork.tag; backend = $b; ctx = $ctx; loaded = 'False'
            layers_offloaded = 0; layers_total = 0; prompt_tps = ''; gen_tps = ''
            vram_used_mb = ''; vram_free_mb = ''; shared_delta_mb = ''; spill = ''; ram_mb = ''
        }
        $proc = Start-BonsaiServer -Config $cfg -Backend $b -CtxSize $ctx -LogDir $logDir
        try {
            if (Wait-ServerReady -Process $proc -Port $cfg.port) {
                $row.loaded = 'True'
                $off = Get-OffloadInfo -LogText (Get-Content (Join-Path $logDir 'server.err.log') -Raw)
                if ($off) { $row.layers_offloaded = $off.Offloaded; $row.layers_total = $off.Total }
                $r = Invoke-BonsaiChat -Port $cfg.port -Prompt $prompt -MaxTokens 256
                $after = Get-GpuMemoryMB
                $proc.Refresh()
                $sharedDelta = $after.Shared - $before.Shared
                $row.prompt_tps = Fmt $r.timings.prompt_per_second
                $row.gen_tps = Fmt $r.timings.predicted_per_second
                $row.vram_used_mb = Fmt $after.Dedicated
                $row.vram_free_mb = Fmt ($totalMB - $after.Dedicated)
                $row.shared_delta_mb = Fmt $sharedDelta
                $row.spill = "$($sharedDelta -gt 512)"
                $row.ram_mb = Fmt ($proc.WorkingSet64 / 1MB)
            }
        } finally {
            Stop-BonsaiServer -Process $proc
        }
        [pscustomobject]$row | Export-Csv -Path $csv -Append -NoTypeInformation -Encoding ASCII
        Write-Host "$b ctx=$ctx charge=$($row.loaded) gen=$($row.gen_tps) t/s vram_libre=$($row.vram_free_mb) Mo debordement=$($row.spill)"
        Start-Sleep -Seconds 3
        if ($row.loaded -ne 'True') { break }
    }
}

$tag = $cfg.fork.tag
$best = Select-BestRow -Rows @(Import-Csv $csv | Where-Object { $_.tag -eq $tag })
if ($best) { Write-Host "RECOMMANDATION : backend=$($best.backend) ctxSize=$($best.ctx) ($($best.gen_tps) t/s)" }
else { Write-Host 'AUCUNE variante GPU exploitable : ouvrir le sous-projet 2' }
