param(
    [string]$ModelPath = '',
    [int[]]$Depths = @(0, 4096),
    [int]$Repetitions = 3
)
# Balaye la geometrie du produit matrice-vecteur PTQ1_0 sur RDNA4 (generation) : warps et lignes par bloc.
# Chaque essai recompile la variante hip ; le fichier d'origine est remis et recompile a la fin.
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot\lib\Bonsai.psm1" -Force

$root = Get-BonsaiRoot
$cfg = Get-BonsaiConfig
if ($ModelPath) {
    if (-not (Test-Path $ModelPath)) { throw "Modele introuvable : $ModelPath" }
    $cfg.modelPath = $ModelPath
}
$file = Join-Path $root 'vendor\llama.cpp\ggml\src\ggml-cuda\mmvq-ptq1_0-rdna4.h'
if (-not (Test-Path $file)) { throw 'Reglage absent : appliquer patches\0009 (scripts\patch.ps1)' }
$orig = [IO.File]::ReadAllText($file)

# Warps par bloc, lignes par bloc. Le premier est le reglage d'origine du fork.
$candidates = @(
    @{ W = 1; R = 1 },
    @{ W = 2; R = 1 },
    @{ W = 4; R = 1 },
    @{ W = 8; R = 1 },
    @{ W = 1; R = 2 },
    @{ W = 1; R = 4 },
    @{ W = 2; R = 2 },
    @{ W = 4; R = 2 }
)

$exe = Get-BenchExe -Backend hip
$bin = Join-Path $env:HIP_PATH 'bin'
if ($env:PATH -notlike "*$bin*") { $env:PATH = "$bin;$env:PATH" }
$env:GGML_HIP_FATTN_WMMA_D256 = '1'
$outDir = Join-Path $root 'bench\profile'
New-Item -ItemType Directory -Force $outDir | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd-HHmm'
$summary = Join-Path $outDir "$stamp-sweep-mmvq-ptq1.csv"
$results = @()

try {
    foreach ($c in $candidates) {
        $label = "w$($c.W)-r$($c.R)"
        $text = $orig -replace 'PTQ1_0_RDNA4_MMVQ_NWARPS \d+', "PTQ1_0_RDNA4_MMVQ_NWARPS $($c.W)" -replace 'PTQ1_0_RDNA4_MMVQ_ROWS +\d+', "PTQ1_0_RDNA4_MMVQ_ROWS   $($c.R)"
        [IO.File]::WriteAllText($file, $text)
        Write-Host "== $label : compilation"
        & "$PSScriptRoot\build.ps1" -Backend hip | Out-Null
        if ($LASTEXITCODE -ne 0) {
            Write-Host "   compilation echouee"
            $results += [pscustomobject]@{ reglage = $label; profondeur = ''; generation_tps = 'echec compilation' }
            continue
        }
        $a = Get-ProfileArgs -Config $cfg -Backend hip -Depths $Depths -PromptTokens 0 -GenTokens 128 -Repetitions $Repetitions
        $csv = Join-Path $outDir "$stamp-sweep-mmvq-ptq1-$label.csv"
        $log = Join-Path $outDir "$stamp-sweep-mmvq-ptq1-$label.log"
        $p = Start-Process -FilePath $exe -ArgumentList $a -PassThru -NoNewWindow -Wait -RedirectStandardOutput $csv -RedirectStandardError $log
        if ($p.ExitCode -ne 0) {
            Write-Host "   mesure echouee, journal : $log"
            $results += [pscustomobject]@{ reglage = $label; profondeur = ''; generation_tps = 'echec mesure' }
            continue
        }
        foreach ($r in @(Import-Csv $csv)) {
            $tps = [math]::Round([double]$r.avg_ts, 2)
            Write-Host ("   profondeur={0,6} generation {1,7} t/s (+/- {2})" -f $r.n_depth, $tps, [math]::Round([double]$r.stddev_ts, 2))
            $results += [pscustomobject]@{ reglage = $label; profondeur = $r.n_depth; generation_tps = $tps }
        }
    }
} finally {
    [IO.File]::WriteAllText($file, $orig)
    $results | Export-Csv -Path $summary -NoTypeInformation -Encoding ASCII
    Write-Host "Reglage d'origine remis, recompilation..."
    & "$PSScriptRoot\build.ps1" -Backend hip | Out-Null
    Write-Host "Resume : $summary"
}
