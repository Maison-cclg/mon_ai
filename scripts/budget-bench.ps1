param(
    [int[]]$Budgets = @(6144, 3072, 1536, 0),
    [string[]]$Settings = @(),
    [int]$Repetitions = 2,
    [int]$MaxTokens = 12000,
    [string]$Recheck = ''
)
# Compare des reglages de reflexion sur des taches qui demandent de reflechir : quatre taches de code, dont chaque
# reponse est executee avec node contre des tests, et trois questions en francais a reponse verifiable.
# On mesure le temps, les tokens produits et la justesse.
# Un seul demarrage du serveur : effort et plafond sont passes a chaque requete (reasoning_effort,
# reasoning_budget_tokens). Plafond 0 = sans reflexion (enable_thinking false).
# -Settings 'medium/6144','high/6144','high/12288' : couples effort/plafond ; sinon -Budgets avec l'effort de la config.
# -Recheck <csv> : reverifie avec node les reponses deja enregistrees d'un passage precedent, sans serveur.
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot\lib\Bonsai.psm1" -Force

$node = Get-Command node -ErrorAction SilentlyContinue
if (-not $node) { throw 'node introuvable dans le PATH (necessaire pour verifier les reponses)' }

$root = Get-BonsaiRoot
$cfg = Get-BonsaiConfig

$format = 'Reponds avec un seul bloc de code JavaScript (CommonJS, module.exports), sans dependance, sans exemple d utilisation.'
$tasks = @(
    @{ Name = 'jours-feries'
        Prompt = "Ecris une fonction joursFeries(annee) qui renvoie les 11 jours feries de France metropolitaine, tries par date, sous la forme { date: 'AAAA-MM-JJ', nom: '...' } : 1er janvier, lundi de Paques, 1er mai, 8 mai, Ascension (Paques + 39 jours), lundi de Pentecote (Paques + 50 jours), 14 juillet, 15 aout, 1er novembre, 11 novembre, 25 decembre. Calcule Paques sans table. Exporte-la avec module.exports = { joursFeries }. $format"
        Check = @'
const assert = require('assert');
const m = require('./sol.js'); const f = m.joursFeries || m;
const d = y => f(y).map(x => x.date);
assert.deepStrictEqual(d(2025), ['2025-01-01','2025-04-21','2025-05-01','2025-05-08','2025-05-29','2025-06-09','2025-07-14','2025-08-15','2025-11-01','2025-11-11','2025-12-25']);
assert.deepStrictEqual(d(2024), ['2024-01-01','2024-04-01','2024-05-01','2024-05-08','2024-05-09','2024-05-20','2024-07-14','2024-08-15','2024-11-01','2024-11-11','2024-12-25']);
assert.deepStrictEqual(d(2038).slice(1, 2), ['2038-04-26']);
'@ },
    @{ Name = 'romains'
        Prompt = "Ecris deux fonctions : versRomain(n) qui convertit un entier de 1 a 3999 en chiffres romains (forme soustractive standard, ex. 1994 -> 'MCMXCIV'), et depuisRomain(s) qui fait l inverse et leve une Error si la chaine n est pas un nombre romain valide en forme standard (ex. 'IIII', 'VX', 'IC', 'MMMM', ''). Exporte-les avec module.exports = { versRomain, depuisRomain }. $format"
        Check = @'
const assert = require('assert');
const { versRomain, depuisRomain } = require('./sol.js');
assert.strictEqual(versRomain(1994), 'MCMXCIV');
assert.strictEqual(versRomain(3999), 'MMMCMXCIX');
assert.strictEqual(versRomain(4), 'IV');
for (let n = 1; n <= 3999; n++) assert.strictEqual(depuisRomain(versRomain(n)), n);
for (const s of ['IIII', 'VX', 'IC', 'MMMM', '', 'IIV', 'XM', 'VV']) assert.throws(() => depuisRomain(s), s);
'@ },
    @{ Name = 'semaine-iso'
        Prompt = "Ecris une fonction semaineIso(texte) qui recoit une date 'AAAA-MM-JJ' et renvoie { annee, semaine } selon la norme ISO 8601 (semaines du lundi au dimanche, la semaine 1 contient le premier jeudi de l annee ; l annee ISO peut differer de l annee civile). N utilise pas toISOString et ne depends pas du fuseau horaire. Exporte-la avec module.exports = { semaineIso }. $format"
        Check = @'
const assert = require('assert');
const m = require('./sol.js'); const f = m.semaineIso || m;
const t = (s, a, w) => assert.deepStrictEqual({ annee: f(s).annee, semaine: f(s).semaine }, { annee: a, semaine: w }, s);
t('2025-10-17', 2025, 42); t('2021-01-03', 2020, 53); t('2024-12-30', 2025, 1);
t('2026-01-01', 2026, 1); t('2027-01-01', 2026, 53); t('2008-12-29', 2009, 1); t('2010-01-03', 2009, 53);
'@ },
    @{ Name = 'duree'
        Prompt = "Ecris une fonction lireDuree(texte) qui convertit une duree ecrite comme '1h30m15s', '2h', '45m', '90s' ou '1h05' (heures puis minutes sans unite) en nombre total de secondes. Les unites apparaissent au plus une fois, dans l ordre h, m, s ; espaces interdits. Leve une Error pour toute autre forme, par exemple '', 'h', '1m2h', '1h1h', '1,5h', '1h 30m', '-1h'. Exporte-la avec module.exports = { lireDuree }. $format"
        Check = @'
const assert = require('assert');
const m = require('./sol.js'); const f = m.lireDuree || m;
assert.strictEqual(f('1h30m15s'), 5415); assert.strictEqual(f('2h'), 7200); assert.strictEqual(f('45m'), 2700);
assert.strictEqual(f('90s'), 90); assert.strictEqual(f('1h05'), 3900); assert.strictEqual(f('3m7s'), 187);
for (const s of ['', 'h', '1m2h', '1h1h', '1,5h', '1h 30m', '-1h', 'abc']) assert.throws(() => f(s), s);
'@ }
)

# Questions en francais : la derniere ligne de la reponse est comparee a l'attendu.
$tasks += @(
    @{ Name = 'dates'; Kind = 'text'
        Prompt = "Combien de jours separent le 1er mars 2025 du 15 avril 2025 ? Compte le 1er mars mais pas le 15 avril. Termine ta reponse par une ligne contenant uniquement le nombre."
        Verify = { param($last) $last -match '^\D*\b45\b\D*$' } },
    @{ Name = 'horaire'; Kind = 'text'
        Prompt = "Un train part a 14h05. Le trajet dure 2h47, et un arret de 18 minutes s'y ajoute. A quelle heure arrive-t-il ? Termine ta reponse par une ligne contenant uniquement l'heure au format HHhMM."
        Verify = { param($last) $last -match '\b17\s*h\s*10\b' } },
    @{ Name = 'portions'; Kind = 'text'
        Prompt = "Une recette pour 6 personnes demande 450 g de riz et 1,2 L de bouillon. Quelles quantites pour 1 personne ? Termine ta reponse par une ligne exactement au format : riz X g, bouillon Y ml"
        Verify = { param($last) $last -match 'riz\s*:?\s*75\s*g' -and $last -match 'bouillon\s*:?\s*200\s*ml' } }
)

# Reglages : couples effort/plafond.
if ($Settings.Count -eq 0) { $Settings = @($Budgets | ForEach-Object { "$($cfg.reasoningEffort)/$_" }) }
$plan = @($Settings | ForEach-Object {
        $e, $b = "$_" -split '/'
        @{ Effort = $e; Budget = [int]$b; Label = "$e/$b" }
    })

$outDir = Join-Path $root 'bench\budget'
New-Item -ItemType Directory -Force $outDir | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd-HHmm'
$csv = Join-Path $outDir "$stamp-budget-bench.csv"
$work = Join-Path $outDir "$stamp-reponses"
New-Item -ItemType Directory -Force $work | Out-Null

function Invoke-NodeCheck([string]$dir) {
    $p = Start-Process -FilePath $node.Source -ArgumentList 'check.js' -WorkingDirectory $dir -PassThru -NoNewWindow `
        -RedirectStandardOutput (Join-Path $dir 'out.txt') -RedirectStandardError (Join-Path $dir 'err.txt')
    # Sous PowerShell 5.1, ExitCode reste vide si le handle du processus n'est pas lu avant sa fin.
    $null = $p.Handle
    if (-not $p.WaitForExit(20000)) { Stop-Process -Id $p.Id -Force; return 'trop long' }
    $p.WaitForExit()
    if ($p.ExitCode -eq 0) { return 'juste' }
    $err = Get-Content -Raw -Encoding UTF8 (Join-Path $dir 'err.txt') -ErrorAction SilentlyContinue
    $first = (("$err" -split "`n") | Where-Object { $_ -match 'Error' } | Select-Object -First 1)
    "faux : $("$first".Trim())"
}

function Test-Answer([string]$content, [string]$check, [string]$dir) {
    $blocks = [regex]::Matches($content, '(?s)```(?:javascript|js)?[ \t]*\r?\n(.*?)```')
    if ($blocks.Count -eq 0) { return 'pas de code' }
    $code = ($blocks | Sort-Object { $_.Groups[1].Value.Length } -Descending | Select-Object -First 1).Groups[1].Value
    New-Item -ItemType Directory -Force $dir | Out-Null
    Set-Content -Path (Join-Path $dir 'sol.js') -Value $code -Encoding UTF8
    Set-Content -Path (Join-Path $dir 'check.js') -Value $check -Encoding UTF8
    Invoke-NodeCheck $dir
}

function Test-TextAnswer([string]$content, $verify) {
    $lines = @(("$content" -split "`n") | ForEach-Object { ($_ -replace '[*`]', '').Trim() } | Where-Object { $_ })
    if ($lines.Count -eq 0) { return 'pas de reponse' }
    $last = $lines[-1]
    if (& $verify $last) { 'juste' } else { "faux : $last" }
}

function Show-Summary($rows) {
    $key = if ($rows.Count -gt 0 -and $rows[0].PSObject.Properties['reglage']) { 'reglage' } else { 'plafond' }
    Write-Host ''
    Write-Host 'Bilan par reglage :'
    foreach ($g in ($rows | Group-Object $key)) {
        $ok = @($g.Group | Where-Object { $_.verdict -eq 'juste' }).Count
        $sec = ($g.Group | Measure-Object duree_s -Sum).Sum
        $tok = ($g.Group | Measure-Object tokens -Sum).Sum
        Write-Host ("   {0,-12} : justes {1,2}/{2}  duree totale {3,6} s  tokens {4,7}" -f $g.Name, $ok, $g.Count, [math]::Round($sec), $tok)
    }
    Write-Host 'Justes par tache et reglage :'
    foreach ($g in ($rows | Group-Object tache, $key)) {
        $ok = @($g.Group | Where-Object { $_.verdict -eq 'juste' }).Count
        Write-Host ("   {0,-24} {1}/{2}  {3,6} s" -f $g.Name, $ok, $g.Count, [math]::Round(($g.Group | Measure-Object duree_s -Average).Average))
    }
}

if ($Recheck) {
    if (-not (Test-Path $Recheck)) { throw "Resultats introuvables : $Recheck" }
    $dirRep = $Recheck -replace '-budget-bench\.csv$', '-reponses'
    $rows = @(Import-Csv $Recheck)
    foreach ($r in $rows) {
        $dir = if ($r.PSObject.Properties['effort']) { Join-Path $dirRep "$($r.tache)-$($r.effort)-b$($r.plafond)-$($r.passage)" }
               else { Join-Path $dirRep "$($r.tache)-b$($r.plafond)-$($r.passage)" }
        if (Test-Path (Join-Path $dir 'sol.js')) { $r.verdict = Invoke-NodeCheck $dir }
        # Export-Csv ecrit les decimales avec la virgule du systeme : [double]'148,5' donnerait 1485.
        foreach ($k in 'tokens', 'duree_s') { $r.$k = [double]::Parse("$($r.$k)".Replace(',', '.'), [Globalization.CultureInfo]::InvariantCulture) }
        Write-Host ("   {0,-13} plafond {1,5}  passage {2}  {3}" -f $r.tache, $r.plafond, $r.passage, $r.verdict)
    }
    $rows | Export-Csv -Path $Recheck -NoTypeInformation -Encoding UTF8
    Show-Summary $rows
    return
}

$logDir = Join-Path $outDir 'logs'
Write-Host '== demarrage du serveur'
$proc = Start-BonsaiServer -Config $cfg -Backend $cfg.backend -LogDir $logDir
$rows = @()
try {
    if (-not (Wait-ServerReady -Process $proc -Port $cfg.port)) {
        Get-Content (Join-Path $logDir 'server.err.log') -Tail 15
        throw 'serveur non demarre'
    }
    for ($rep = 1; $rep -le $Repetitions; $rep++) {
        foreach ($t in $tasks) {
            foreach ($s in $plan) {
                $b = $s.Budget
                $body = @{ messages = @(@{ role = 'user'; content = $t.Prompt }); max_tokens = $MaxTokens; stream = $false }
                if ($b -gt 0) { $body.reasoning_budget_tokens = $b; $body.reasoning_effort = $s.Effort }
                else { $body.chat_template_kwargs = @{ enable_thinking = $false } }
                $json = $body | ConvertTo-Json -Depth 10
                $sw = [Diagnostics.Stopwatch]::StartNew()
                $r = Invoke-RestMethod -Method Post -Uri "http://127.0.0.1:$($cfg.port)/v1/chat/completions" `
                    -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($json)) -TimeoutSec 3600
                $sw.Stop()
                $msg = $r.choices[0].message
                $name = "$($t.Name)-$($s.Effort)-b$b-$rep"
                $r | ConvertTo-Json -Depth 20 | Set-Content -Path (Join-Path $work "$name.json") -Encoding UTF8
                $verdict = if ($t.Kind -eq 'text') { Test-TextAnswer -content "$($msg.content)" -verify $t.Verify }
                           else { Test-Answer -content "$($msg.content)" -check $t.Check -dir (Join-Path $work $name) }
                $think = if ($msg.PSObject.Properties['reasoning_content']) { "$($msg.reasoning_content)".Length } else { 0 }
                $row = [pscustomobject]@{
                    reglage = $s.Label; effort = $s.Effort; plafond = $b; tache = $t.Name; passage = $rep
                    tokens = [int]$r.timings.predicted_n; reflexion_car = $think
                    duree_s = [math]::Round($sw.Elapsed.TotalSeconds, 1)
                    tps = [math]::Round([double]$r.timings.predicted_per_second, 1)
                    fin = "$($r.choices[0].finish_reason)"; verdict = $verdict
                }
                $rows += $row
                Write-Host ("   {0,-17} {1,-12} passage {2}  {3,6} tokens {4,7} s  {5,5} t/s  {6}" -f `
                    $t.Name, $s.Label, $rep, $row.tokens, $row.duree_s, $row.tps, $verdict)
            }
        }
    }
} finally {
    Stop-BonsaiServer -Process $proc
    $rows | Export-Csv -Path $csv -NoTypeInformation -Encoding UTF8
}

Show-Summary $rows
Write-Host "Detail : $csv"
Write-Host "Reponses et code teste : $work"
