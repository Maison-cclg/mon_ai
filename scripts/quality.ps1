param(
    [string]$Ptq1Path = 'C:\models_ai\Ternary-Bonsai-2-27B-PTQ1_0.gguf',
    [string]$Pq2Path = 'C:\models_ai\Ternary-Bonsai-2-27B-PQ2_0.gguf',
    [int]$Chunks = 4,
    [int]$Ctx = 512
)
# Mesure objective de la qualite des calculs : les probabilites du modele PTQ1_0 sur un texte fixe sont
# calculees une fois sur CPU (noyaux independants de nos patches ROCm), puis chaque configuration ROCm
# est comparee a cette reference par divergence de Kullback-Leibler (KLD) et taux de meme token prefere.
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot\lib\Bonsai.psm1" -Force

$root = Get-BonsaiRoot
$cfg = Get-BonsaiConfig
foreach ($b in 'cpu', 'hip') {
    $exe = Join-Path $root "build\$b\bin\llama-perplexity.exe"
    if (-not (Test-Path $exe)) { throw "Binaire absent : $exe (lancer scripts\build.ps1 -Backend $b)" }
}
foreach ($m in $Ptq1Path, $Pq2Path) { if (-not (Test-Path $m)) { throw "Modele introuvable : $m" } }
if ($env:HIP_PATH) {
    $bin = Join-Path $env:HIP_PATH 'bin'
    if ($env:PATH -notlike "*$bin*") { $env:PATH = "$bin;$env:PATH" }
}

$outDir = Join-Path $root 'bench\quality'
New-Item -ItemType Directory -Force $outDir | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd-HHmm'

# Texte de reference : la documentation du projet (assez long pour plusieurs blocs de $Ctx tokens).
$text = Join-Path $outDir 'texte.txt'
$docs = Get-ChildItem (Join-Path $root 'docs') -Recurse -Filter *.md | Sort-Object FullName
($docs | ForEach-Object { Get-Content -Raw -Path $_.FullName }) -join "`n`n" | Set-Content -Path $text -Encoding UTF8

$ref = Join-Path $outDir 'reference-cpu.kld'

function Invoke-Perplexity {
    param([string]$Backend, [string]$Model, [string]$Name, [string[]]$Extra, [hashtable]$Env = @{})
    $exe = Join-Path $root "build\$Backend\bin\llama-perplexity.exe"
    $ngl = if ($Backend -eq 'cpu') { 0 } else { 99 }
    $a = @('-m', ('"' + $Model + '"'), '-f', ('"' + $text + '"'), '-c', $Ctx, '--chunks', $Chunks, '-ngl', $ngl, '-fa', 'auto') + $Extra
    $log = Join-Path $outDir "$stamp-$Name.log"
    $saved = @{}
    foreach ($k in $Env.Keys) { $saved[$k] = [Environment]::GetEnvironmentVariable($k); Set-Item -Path "Env:$k" -Value $Env[$k] }
    try {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $p = Start-Process -FilePath $exe -ArgumentList ($a | ForEach-Object { "$_" }) -PassThru -NoNewWindow -Wait `
            -RedirectStandardOutput "$log.out" -RedirectStandardError $log
        $sw.Stop()
    } finally {
        foreach ($k in $saved.Keys) { if ($null -eq $saved[$k]) { Remove-Item "Env:$k" -ErrorAction SilentlyContinue } else { Set-Item -Path "Env:$k" -Value $saved[$k] } }
    }
    $all = (Get-Content -Raw $log) + "`n" + (Get-Content -Raw "$log.out" -ErrorAction SilentlyContinue)
    if ($p.ExitCode -ne 0) { Write-Host "   ECHEC (code $($p.ExitCode)), journal : $log"; return $null }
    $get = { param($pat) $m = [regex]::Match($all, $pat); if ($m.Success) { $m.Groups[1].Value } else { '' } }
    [pscustomobject]@{
        essai = $Name
        ppl = & $get 'Mean PPL\(Q\)\s*:\s*([0-9.]+)'
        ppl_ref = & $get 'Final estimate: PPL = ([0-9.]+)'
        kld = & $get 'Mean\s+KLD:\s*([0-9.]+)'
        meme_top = & $get 'Same top p:\s*([0-9.]+)'
        duree_s = [math]::Round($sw.Elapsed.TotalSeconds)
    }
}

Write-Host "== Reference CPU (PTQ1_0, $Chunks blocs de $Ctx tokens) : plusieurs minutes"
$r0 = Invoke-Perplexity -Backend cpu -Model $Ptq1Path -Name 'reference-cpu' -Extra @('-b', $Ctx, '--kl-divergence-base', ('"' + $ref + '"'))
if (-not $r0) { throw 'La reference CPU a echoue' }
Write-Host "   PPL = $($r0.ppl_ref)  ($($r0.duree_s) s)"

$wmma = @{ GGML_HIP_FATTN_WMMA_D256 = $(if ($cfg.hipWmmaD256) { '1' } else { '0' }) }
$runs = @(
    @{ Name = 'hip-ptq1-lots';           Model = $Ptq1Path; Extra = @('-b', $Ctx);             Env = $wmma },
    @{ Name = 'hip-ptq1-lots-sans-mmq';  Model = $Ptq1Path; Extra = @('-b', $Ctx);             Env = $wmma + @{ GGML_CUDA_PTQ1_0_MMQ_MAX_BATCH = '0' } },
    @{ Name = 'hip-ptq1-token-par-token'; Model = $Ptq1Path; Extra = @('-b', '1', '-ub', '1'); Env = $wmma },
    @{ Name = 'hip-pq2-lots';            Model = $Pq2Path;  Extra = @('-b', $Ctx);             Env = $wmma }
)
$rows = @($r0)
foreach ($r in $runs) {
    Write-Host "== $($r.Name)"
    $res = Invoke-Perplexity -Backend hip -Model $r.Model -Name $r.Name -Extra ($r.Extra + @('--kl-divergence-base', ('"' + $ref + '"'), '--kl-divergence')) -Env $r.Env
    if ($res) {
        Write-Host ("   PPL = {0}  KLD = {1}  meme token prefere = {2} %  ({3} s)" -f $res.ppl, $res.kld, $res.meme_top, $res.duree_s)
        $rows += $res
    }
}
$csv = Join-Path $outDir "$stamp-qualite.csv"
$rows | Export-Csv -Path $csv -NoTypeInformation -Encoding ASCII
Write-Host ''
Write-Host 'Lecture : KLD < 0,01 et meme token > 98 % = calcul equivalent a la reference CPU.'
Write-Host '          KLD > 0,1 ou meme token < 90 % = calcul degrade.'
Write-Host "Resultats : $csv"
