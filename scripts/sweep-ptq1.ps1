param(
    [string]$ModelPath = 'C:\models_ai\Ternary-Bonsai-2-27B-PTQ1_0.gguf',
    [int[]]$Depths = @(0, 16384),
    [int]$Repetitions = 2
)
# Balaye les reglages RDNA4 de la ligne PTQ1_0 J=128 (lecture par lots de 512 tokens).
# Chaque essai recompile la variante hip ; le fichier d'origine est remis et recompile a la fin.
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot\lib\Bonsai.psm1" -Force

$root = Get-BonsaiRoot
$cfg = Get-BonsaiConfig
if (-not (Test-Path $ModelPath)) { throw "Modele introuvable : $ModelPath" }
$cfg.modelPath = $ModelPath
$file = Join-Path $root 'vendor\llama.cpp\ggml\src\ggml-cuda\mmq-config-rdna4.cuh'
$orig = [IO.File]::ReadAllText($file)
$pattern = 'CASE\(GGML_TYPE_PTQ1_0,\s*\d+,\s*\d+,\s*\d+,\s*128,(\s*GGML_CUDA_MMQ_SRAM_LAYOUT_Q8_0,\s*MMQ_ITER_K,)\s*(true|false),\s*(true|false)\);'
if ([regex]::Matches($orig, $pattern).Count -ne 2) { throw 'Lignes PTQ1_0 J=128 introuvables : appliquer patches\0007 (scripts\patch.ps1)' }

# Fils, occupation, hauteur de tuile I, stream-k. Le premier est le reglage retenu (copie de PQ2_0).
# Sur AMD chaque warp de 32 fils traite 16 lignes de tuile : il faut exactement I/16 warps, soit 2*I fils.
# Un autre nombre de fils fait calculer des lignes hors tuile (cas du patch 0008, retire par 0011).
$candidates = @(
    @{ N = 256; O = 2; I = 128; SK = 'false' },
    @{ N = 256; O = 1; I = 128; SK = 'false' },
    @{ N = 256; O = 3; I = 128; SK = 'false' },
    @{ N = 128; O = 2; I =  64; SK = 'false' },
    @{ N = 256; O = 2; I = 128; SK = 'true' }
)
foreach ($c in $candidates) { if ($c.N -ne 2 * $c.I) { throw "Reglage invalide n$($c.N)-i$($c.I) : il faut 2*I fils" } }

$exe = Get-BenchExe -Backend hip
$bin = Join-Path $env:HIP_PATH 'bin'
if ($env:PATH -notlike "*$bin*") { $env:PATH = "$bin;$env:PATH" }
$env:GGML_HIP_FATTN_WMMA_D256 = '1'
$outDir = Join-Path $root 'bench\profile'
New-Item -ItemType Directory -Force $outDir | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd-HHmm'
$summary = Join-Path $outDir "$stamp-sweep-ptq1.csv"
$results = @()

try {
    foreach ($c in $candidates) {
        $label = "n$($c.N)-o$($c.O)-i$($c.I)-sk$($c.SK)"
        $text = [regex]::Replace($orig, $pattern, { param($m) "CASE(GGML_TYPE_PTQ1_0, $($c.N), $($c.O), $($c.I), 128,$($m.Groups[1].Value) $($c.SK), $($m.Groups[3].Value));" })
        [IO.File]::WriteAllText($file, $text)
        Write-Host "== $label : compilation"
        & "$PSScriptRoot\build.ps1" -Backend hip | Out-Null
        if ($LASTEXITCODE -ne 0) {
            Write-Host "   compilation echouee"
            $results += [pscustomobject]@{ reglage = $label; profondeur = ''; lecture_tps = 'echec compilation' }
            continue
        }
        $a = Get-ProfileArgs -Config $cfg -Backend hip -Depths $Depths -GenTokens 0 -Repetitions $Repetitions
        $csv = Join-Path $outDir "$stamp-sweep-ptq1-$label.csv"
        $log = Join-Path $outDir "$stamp-sweep-ptq1-$label.log"
        $p = Start-Process -FilePath $exe -ArgumentList $a -PassThru -NoNewWindow -Wait -RedirectStandardOutput $csv -RedirectStandardError $log
        if ($p.ExitCode -ne 0) {
            Write-Host "   mesure echouee, journal : $log"
            $results += [pscustomobject]@{ reglage = $label; profondeur = ''; lecture_tps = 'echec mesure' }
            continue
        }
        foreach ($r in @(Import-Csv $csv)) {
            $tps = [math]::Round([double]$r.avg_ts, 1)
            Write-Host ("   profondeur={0,6} lecture {1,8} t/s" -f $r.n_depth, $tps)
            $results += [pscustomobject]@{ reglage = $label; profondeur = $r.n_depth; lecture_tps = $tps }
        }
    }
} finally {
    [IO.File]::WriteAllText($file, $orig)
    $results | Export-Csv -Path $summary -NoTypeInformation -Encoding ASCII
    Write-Host "Reglage d'origine remis, recompilation..."
    & "$PSScriptRoot\build.ps1" -Backend hip | Out-Null
    Write-Host "Resume : $summary"
}
