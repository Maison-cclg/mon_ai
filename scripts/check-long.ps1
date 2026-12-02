param(
    [ValidateSet('cpu', 'vulkan', 'hip')][string]$Backend = 'hip',
    [string]$ModelPath = '',
    [switch]$NoPtq1Mmq
)
# Justesse sur un long prompt (plusieurs lots de 512 tokens) : check.ps1 n'envoie que des prompts courts,
# qui ne passent pas par les memes noyaux de lecture par lots.
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot\lib\Bonsai.psm1" -Force

$root = Get-BonsaiRoot
$cfg = Get-BonsaiConfig
if ($ModelPath) {
    if (-not (Test-Path $ModelPath)) { throw "Modele introuvable : $ModelPath" }
    $cfg.modelPath = $ModelPath
}

# Un secret au milieu de trois fichiers du projet, puis deux questions dont la reponse est dans le texte.
$files = @('scripts\bench.ps1', 'scripts\build.ps1', 'scripts\lib\Bonsai.psm1', 'scripts\profile.ps1')
$parts = foreach ($f in $files) { "Fichier $($f.Replace('\', '/')) :`n" + (Get-Content -Raw -Path (Join-Path $root $f)) }
$half = [int]($parts.Count / 2)
$doc = (($parts[0..($half - 1)]) -join "`n`n") + "`n`n# Note interne : le mot de passe du coffre est ORNITHORYNQUE-4271.`n`n" + (($parts[$half..($parts.Count - 1)]) -join "`n`n")
$cases = @(
    @{ Q = 'Quel est le mot de passe du coffre mentionne dans la note interne ? Reponds uniquement par le mot de passe.'; Pattern = 'ORNITHORYNQUE-4271' },
    @{ Q = 'Dans scripts/build.ps1, quelle valeur est passee a -DGPU_TARGETS ? Reponds uniquement par la valeur.'; Pattern = '\bgfx1200\b' }
)

$oldPtq = $env:GGML_CUDA_PTQ1_0_MMQ_MAX_BATCH
if ($NoPtq1Mmq) { $env:GGML_CUDA_PTQ1_0_MMQ_MAX_BATCH = '0' } else { Remove-Item Env:GGML_CUDA_PTQ1_0_MMQ_MAX_BATCH -ErrorAction SilentlyContinue }
$logDir = Join-Path $root "build\$Backend\logs-long"
$proc = Start-BonsaiServer -Config $cfg -Backend $Backend -LogDir $logDir
$fail = 0
try {
    if (-not (Wait-ServerReady -Process $proc -Port $cfg.port)) { throw "Le serveur n'a pas demarre, journal : $logDir" }
    foreach ($c in $cases) {
        $body = @{
            messages = @(@{ role = 'user'; content = "$doc`n`n$($c.Q)" })
            max_tokens = 2000; temperature = 0; seed = 42; stream = $false
            chat_template_kwargs = @{ enable_thinking = $false }
        } | ConvertTo-Json -Depth 6
        $r = Invoke-RestMethod -Method Post -Uri "http://127.0.0.1:$($cfg.port)/v1/chat/completions" `
            -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 1800
        $text = "$($r.choices[0].message.content)"
        $n = $r.timings.prompt_n
        if ($text -match $c.Pattern) { Write-Host "OK    ($n tokens lus) $($c.Q)" }
        else {
            $fail++
            $shown = if ($text.Length -gt 200) { $text.Substring(0, 200) } else { $text }
            Write-Host "FAUX  ($n tokens lus) $($c.Q)"; Write-Host "      recu : $shown"
        }
    }
} finally {
    Stop-BonsaiServer -Process $proc
    $env:GGML_CUDA_PTQ1_0_MMQ_MAX_BATCH = $oldPtq
}
$label = [IO.Path]::GetFileNameWithoutExtension($cfg.modelPath) + $(if ($NoPtq1Mmq) { ' (sans MMQ PTQ1_0)' } else { '' })
if ($fail -gt 0) { Write-Host "ECHEC long prompt $Backend $label : $fail reponse(s) fausse(s) sur $($cases.Count)"; exit 1 }
Write-Host "VALIDE long prompt $Backend $label"
