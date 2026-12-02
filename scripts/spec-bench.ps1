param(
    [string[]]$Only = @(),
    [int]$MaxTokens = 4000,
    [int]$Repetitions = 3,
    [string]$ModelPath = '',
    # Autre modele : config\<nom>.json (par exemple -Model gemma).
    [string]$Model = '',
    # Modele brouillon separe (Gemma 4 : tete MTP publiee a part, -md) : ajoute les reglages gmtp-*.
    [string]$DraftPath = ''
)
# Compare des reglages du decodage speculatif sur quatre taches d'agent de code, avec l'echantillonnage du serveur
# (temperature 1,0 de la config : a temperature 0 ce modele a reflexion boucle et fausse la mesure).
# Pour chaque reglage : demarre le serveur, envoie chaque tache plusieurs fois, verifie la reponse,
# releve vitesse et brouillons acceptes, enregistre les reponses, arrete le serveur.
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot\lib\Bonsai.psm1" -Force

$root = Get-BonsaiRoot
$base = if ($Model) { Get-BonsaiConfig -Path (Join-Path $root "config\$Model.json") } else { Get-BonsaiConfig }
if ($ModelPath) {
    if (-not (Test-Path $ModelPath)) { throw "Modele introuvable : $ModelPath" }
    $base.modelPath = $ModelPath
}

$configs = @(
    @{ Name = 'aucun';          Type = '';             Args = @() },
    @{ Name = 'simple-n12-m48'; Type = 'ngram-simple'; Args = @() },
    @{ Name = 'mod';            Type = 'ngram-mod';    Args = @() },
    @{ Name = 'mod-m16-d32';    Type = 'ngram-mod';    Args = @('--spec-ngram-mod-n-match', '16', '--spec-ngram-mod-n-min', '16', '--spec-ngram-mod-n-max', '32') },
    # Tete MTP du modele (fichier GGUF qui l'embarque, -ModelPath) : propose 1 a 3 tokens a chaque passe.
    @{ Name = 'mtp-d1';         Type = 'draft-mtp';    Args = @('--spec-draft-n-max', '1') },
    @{ Name = 'mtp-d2';         Type = 'draft-mtp';    Args = @('--spec-draft-n-max', '2') },
    @{ Name = 'mtp-d3';         Type = 'draft-mtp';    Args = @('--spec-draft-n-max', '3') },
    @{ Name = 'mtp-d2-mod';     Type = 'draft-mtp,ngram-mod'; Args = @('--spec-draft-n-max', '2') }
)
if ($DraftPath) {
    if (-not (Test-Path $DraftPath)) { throw "Modele brouillon introuvable : $DraftPath" }
    $md = '"' + $DraftPath + '"'
    $configs += @(
        @{ Name = 'gmtp-d2'; Type = 'draft-mtp'; Args = @('-md', $md, '--spec-draft-n-max', '2') },
        @{ Name = 'gmtp-d3'; Type = 'draft-mtp'; Args = @('-md', $md, '--spec-draft-n-max', '3') },
        @{ Name = 'gmtp-d4'; Type = 'draft-mtp'; Args = @('-md', $md, '--spec-draft-n-max', '4') },
        @{ Name = 'gmtp-d6'; Type = 'draft-mtp'; Args = @('-md', $md, '--spec-draft-n-max', '6') },
        # Brouillon MTP plus recherche dans le texte deja ecrit (ngram-mod) : gagne quand le modele recopie.
        @{ Name = 'gmtp-d3-mod'; Type = 'draft-mtp,ngram-mod'; Args = @('-md', $md, '--spec-draft-n-max', '3') }
    )
}
if ($Only.Count -gt 0) { $configs = @($configs | Where-Object { $Only -contains $_.Name }) }
elseif ($DraftPath) { $configs = @($configs | Where-Object { $_.Name -eq 'aucun' -or $_.Name -like 'gmtp-*' }) }
elseif (-not $ModelPath) { $configs = @($configs | Where-Object { $_.Type -notlike 'draft-mtp*' }) }

function Read-ProjectFile([string]$rel) { Get-Content -Raw -Path (Join-Path $root $rel) }
$fence = '```'
$editTool = @{
    type = 'function'
    function = @{
        name = 'edit'
        description = 'Replace oldString with newString in the file at filePath. oldString must match the file exactly.'
        parameters = @{
            type = 'object'
            properties = @{
                filePath  = @{ type = 'string' }
                oldString = @{ type = 'string' }
                newString = @{ type = 'string' }
            }
            required = @('filePath', 'oldString', 'newString')
        }
    }
}
$buildText = Read-ProjectFile 'scripts\build.ps1'
$tasks = @(
    @{ Name = 'reecriture'; Tools = $null; Check = { param($m) "$($m.content)" -match '\$questions' -and "$($m.content)" -notmatch '\$cases\b' -and "$($m.content)" -match 'Invoke-BonsaiChat' }; Messages = @(
        @{ role = 'user'; content = "Voici le fichier scripts/check.ps1 :`n${fence}powershell`n$(Read-ProjectFile 'scripts\check.ps1')`n$fence`nRenomme la variable `$cases en `$questions partout. Reponds uniquement avec le fichier complet modifie, dans un bloc de code." }) },
    @{ Name = 'outil-edit'; Tools = @($editTool); Check = { param($m)
            $calls = @($m.tool_calls | Where-Object { $_.function.name -eq 'edit' })
            if ($calls.Count -eq 0) { return $false }
            foreach ($tc in $calls) {
                $ea = $tc.function.arguments | ConvertFrom-Json
                if (-not $buildText.Contains($ea.oldString) -or "$($ea.newString)" -notmatch 'Clean') { return $false }
            }
            $true }; Messages = @(
        @{ role = 'system'; content = 'Tu es un agent de code. Tu modifies les fichiers uniquement avec l outil edit.' },
        @{ role = 'user'; content = "Fichier scripts/build.ps1 :`n${fence}powershell`n$(Read-ProjectFile 'scripts\build.ps1')`n$fence`nAjoute un parametre [switch]`$Clean ; s'il est present, supprime le dossier `$out avant la compilation." }) },
    @{ Name = 'nouvelle-fonction'; Tools = $null; Check = { param($m) "$($m.content)" -match 'function Get-ModelSizeMB' }; Messages = @(
        @{ role = 'user'; content = "Module PowerShell scripts/lib/Bonsai.psm1 :`n${fence}powershell`n$(Read-ProjectFile 'scripts\lib\Bonsai.psm1')`n$fence`nEcris une fonction Get-ModelSizeMB, dans le style du module, qui renvoie la taille en Mo du fichier modelPath de la config. Donne uniquement le code de la fonction." }) },
    @{ Name = 'explication'; Tools = $null; Check = { param($m) "$($m.content)".Length -gt 200 }; Messages = @(
        @{ role = 'user'; content = "Script scripts/bench.ps1 :`n${fence}powershell`n$(Read-ProjectFile 'scripts\bench.ps1')`n$fence`nExplique en cinq phrases ce que fait ce script." }) }
)

$outDir = Join-Path $root 'bench\spec'
New-Item -ItemType Directory -Force $outDir | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd-HHmm'
$csv = Join-Path $outDir "$stamp-spec-bench.csv"
$respDir = Join-Path $outDir "$stamp-reponses"
New-Item -ItemType Directory -Force $respDir | Out-Null
$rows = @()

foreach ($c in $configs) {
    $cfg = $base | ConvertTo-Json -Depth 10 | ConvertFrom-Json
    $cfg | Add-Member -NotePropertyName specType -NotePropertyValue $c.Type -Force
    $cfg | Add-Member -NotePropertyName specArgs -NotePropertyValue $c.Args -Force
    $logDir = Join-Path $outDir "logs-$($c.Name)"
    Write-Host "== $($c.Name) : demarrage du serveur"
    $proc = Start-BonsaiServer -Config $cfg -Backend $cfg.backend -LogDir $logDir
    try {
        if (-not (Wait-ServerReady -Process $proc -Port $cfg.port)) {
            Get-Content (Join-Path $logDir 'server.err.log') -Tail 15
            Write-Host "   serveur non demarre, reglage ignore"
            continue
        }
        foreach ($t in $tasks) {
          for ($rep = 1; $rep -le $Repetitions; $rep++) {
            $body = @{ messages = $t.Messages; max_tokens = $MaxTokens; stream = $false }
            if ($t.Tools) { $body.tools = $t.Tools }
            $json = $body | ConvertTo-Json -Depth 20
            $sw = [Diagnostics.Stopwatch]::StartNew()
            $r = Invoke-RestMethod -Method Post -Uri "http://127.0.0.1:$($cfg.port)/v1/chat/completions" `
                -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($json)) -TimeoutSec 1800
            $sw.Stop()
            $tm = $r.timings
            $msg = $r.choices[0].message
            $finish = "$($r.choices[0].finish_reason)"
            $ok = $false
            try { $ok = [bool](& $t.Check $msg) } catch { $ok = $false }
            $r | ConvertTo-Json -Depth 20 | Set-Content -Path (Join-Path $respDir "$($c.Name)-$($t.Name)-$rep.json") -Encoding UTF8
            $draft = if ($tm.PSObject.Properties['draft_n']) { [int]$tm.draft_n } else { 0 }
            $acc = if ($tm.PSObject.Properties['draft_n_accepted']) { [int]$tm.draft_n_accepted } else { 0 }
            $row = [pscustomobject]@{
                reglage = $c.Name; tache = $t.Name; passage = $rep
                tokens = [int]$tm.predicted_n; generation_s = [math]::Round([double]$tm.predicted_ms / 1000, 2)
                generation_tps = [math]::Round([double]$tm.predicted_per_second, 1)
                brouillon = $draft; acceptes = $acc
                lecture_s = [math]::Round([double]$tm.prompt_ms / 1000, 2); total_s = [math]::Round($sw.Elapsed.TotalSeconds, 2)
                fin = $finish; valide = $ok
            }
            $rows += $row
            Write-Host ("   {0,-18} {1} {2,5} tokens {3,7} s {4,7} t/s  brouillon {5,5} acceptes {6,5}  fin={7} valide={8}" -f `
                $t.Name, $rep, $row.tokens, $row.generation_s, $row.generation_tps, $draft, $acc, $finish, $ok)
          }
        }
    } finally {
        Stop-BonsaiServer -Process $proc
        $rows | Export-Csv -Path $csv -NoTypeInformation -Encoding ASCII
    }
    Start-Sleep -Seconds 3
}

Write-Host ''
Write-Host 'Bilan par reglage (generation, toutes taches et passages) :'
foreach ($g in ($rows | Group-Object reglage)) {
    $tok = ($g.Group | Measure-Object tokens -Sum).Sum
    $sec = ($g.Group | Measure-Object generation_s -Sum).Sum
    $dr = ($g.Group | Measure-Object brouillon -Sum).Sum
    $ac = ($g.Group | Measure-Object acceptes -Sum).Sum
    $rate = if ($dr -gt 0) { [math]::Round(100 * $ac / $dr) } else { 0 }
    $valid = @($g.Group | Where-Object { $_.valide }).Count
    Write-Host ("   {0,-16} {1,6} tokens en {2,7} s  -> {3,6} t/s  acceptation {4,3} %  valides {5}/{6}" -f $g.Name, $tok, [math]::Round($sec, 1), [math]::Round($tok / [math]::Max($sec, 0.001), 1), $rate, $valid, $g.Count)
}
Write-Host 'Vitesse par tache (t/s, toutes repetitions) :'
foreach ($g in ($rows | Group-Object reglage, tache)) {
    $tok = ($g.Group | Measure-Object tokens -Sum).Sum
    $sec = ($g.Group | Measure-Object generation_s -Sum).Sum
    Write-Host ("   {0,-36} {1,6}" -f $g.Name, [math]::Round($tok / [math]::Max($sec, 0.001), 1))
}
Write-Host "Detail : $csv"
Write-Host "Reponses : $respDir"
