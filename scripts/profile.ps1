param(
    [ValidateSet('cpu', 'vulkan', 'hip')][string]$Backend = 'hip',
    [int[]]$Depths = @(0, 4096, 16384, 49152),
    [int]$Repetitions = 3,
    [ValidateSet('on', 'off', 'auto')][string]$FlashAttn = 'auto',
    [string]$CacheType = 'f16',
    [switch]$WmmaD256,
    [string]$ModelPath = '',
    [switch]$NoPtq1Mmq,
    [int]$PromptTokens = 512,
    [int[]]$UBatch = @()
)
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot\lib\Bonsai.psm1" -Force

$cfg = Get-BonsaiConfig
if ($ModelPath) {
    if (-not (Test-Path $ModelPath)) { throw "Modele introuvable : $ModelPath" }
    $cfg.modelPath = $ModelPath
}
$exe = Get-BenchExe -Backend $Backend
if (-not (Test-Path $exe)) { throw "Binaire absent : $exe (lancer scripts\build.ps1 -Backend $Backend)" }
if (-not (Test-PortFree -Port $cfg.port)) { throw "Port $($cfg.port) utilise : arreter le serveur avant de mesurer" }
if ($Backend -eq 'hip') {
    if (-not $env:HIP_PATH) { throw 'HIP_PATH non defini : SDK ROCm absent' }
    $bin = Join-Path $env:HIP_PATH 'bin'
    if ($env:PATH -notlike "*$bin*") { $env:PATH = "$bin;$env:PATH" }
}

$outDir = Join-Path (Get-BonsaiRoot) 'bench\profile'
New-Item -ItemType Directory -Force $outDir | Out-Null
$name = "$(Get-Date -Format 'yyyyMMdd-HHmm')-$Backend-fa$FlashAttn-$CacheType"
if ($WmmaD256) { $name += '-wmma256' }
if ($ModelPath) { $name += '-' + [IO.Path]::GetFileNameWithoutExtension($ModelPath) }
if ($NoPtq1Mmq) { $name += '-noptq1mmq' }
if ($UBatch.Count -gt 0) { $name += '-ub' + ($UBatch -join '-') }
$csv = Join-Path $outDir "$name.csv"
$log = Join-Path $outDir "$name.log"

$a = Get-ProfileArgs -Config $cfg -Backend $Backend -Depths $Depths -Repetitions $Repetitions -FlashAttn $FlashAttn -CacheType $CacheType `
    -PromptTokens $PromptTokens -UBatch $UBatch
$used = (Get-GpuMemoryMB).Dedicated
if ($used -gt 2048) { Write-Host "ATTENTION : $([math]::Round($used)) Mo de VRAM deja utilises par d'autres programmes, risque de debordement" }
Write-Host "Mesure en cours, progression dans : $log"
$oldWmma = $env:GGML_HIP_FATTN_WMMA_D256
$oldLog = $env:GGML_HIP_FATTN_LOG
$oldPtq = $env:GGML_CUDA_PTQ1_0_MMQ_MAX_BATCH
if ($NoPtq1Mmq) { $env:GGML_CUDA_PTQ1_0_MMQ_MAX_BATCH = '0' } else { Remove-Item Env:GGML_CUDA_PTQ1_0_MMQ_MAX_BATCH -ErrorAction SilentlyContinue }
$env:GGML_HIP_FATTN_WMMA_D256 = if ($WmmaD256) { '1' } else { '0' }
$env:GGML_HIP_FATTN_LOG = '1'
try {
    $p = Start-Process -FilePath $exe -ArgumentList $a -PassThru -NoNewWindow -Wait `
        -RedirectStandardOutput $csv -RedirectStandardError $log
} finally {
    $env:GGML_HIP_FATTN_WMMA_D256 = $oldWmma
    $env:GGML_HIP_FATTN_LOG = $oldLog
    $env:GGML_CUDA_PTQ1_0_MMQ_MAX_BATCH = $oldPtq
}
Select-String -Path $log -Pattern '^fattn:' | ForEach-Object { Write-Host $_.Line }
if ($p.ExitCode -ne 0) {
    Get-Content $log -Tail 20
    throw "llama-bench a echoue (code $($p.ExitCode)), journal : $log"
}

$rows = @(Import-Csv $csv)
foreach ($r in $rows) {
    $kind = if ([int]$r.n_gen -gt 0) { 'generation' } else { 'lecture' }
    Write-Host ("profondeur={0,6} lot={1,5} {2,-10} {3,8} t/s (+/- {4})" -f $r.n_depth, $r.n_ubatch, $kind, [math]::Round([double]$r.avg_ts, 1), [math]::Round([double]$r.stddev_ts, 1))
}
Write-Host "Resultats : $csv"
