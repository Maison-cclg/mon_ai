param(
    [string]$LogPath = '',
    [int]$MinTokens = 0,
    [int]$Width = 60
)
# Lit le journal du serveur (-lv 4) et montre, requete par requete, combien de tokens du prompt ont ete repris
# du contexte deja calcule et combien ont du etre relus, avec la raison : point de reprise restaure, cache en
# RAM recharge, ou relecture complete. Sert a voir pourquoi une conversation OpenCode relit son prompt systeme.
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot\lib\Bonsai.psm1" -Force

if (-not $LogPath) { $LogPath = Join-Path (Get-BonsaiRoot) 'build\serve-logs\server.err.log' }
if (-not (Test-Path $LogPath)) { throw "Journal introuvable : $LogPath" }

$inv = [Globalization.CultureInfo]::InvariantCulture
$rows = @()
$byTask = @{}
$pending = @()
# Journal en UTF-8 : sans -Encoding, PowerShell 5.1 le lit en ANSI et abime les accents des demandes.
foreach ($line in Get-Content -Path $LogPath -Encoding UTF8) {
    if ($line -match 'selected slot by LCP similarity, f_sim_best = ([0-9.]+)') { $pending += "slot LCP $($Matches[1])"; continue }
    if ($line -match 'selected slot by LRU') { $pending += 'slot LRU'; continue }
    if ($line -match 'found better prompt with f_keep = ([0-9.]+)') { $pending += "cache RAM $($Matches[1])"; continue }
    if ($line -match 'task (\d+) \| new prompt, .*task\.n_tokens = (\d+)') {
        $r = [pscustomobject]@{
            tache = [int]$Matches[1]; prompt = [int]$Matches[2]; repris = 0; lus = 0; lecture_s = 0.0; generes = 0
            generation_s = 0.0; tps = 0.0; acceptation = ''; demande = ''
            comment = (@($pending) -join ', ')
        }
        $pending = @()
        $rows += $r
        $byTask[$r.tache] = $r
        continue
    }
    # Avec deux slots, les lignes de deux requetes peuvent s'entremeler : chacune est rattachee par son numero de tache.
    if ($line -notmatch 'task (\d+) \| (.*)$') { continue }
    $r = $byTask[[int]$Matches[1]]
    if (-not $r) { continue }
    $msg = $Matches[2]
    # Debut du dernier message utilisateur (patch 0014) : la question, quand l'application la met en tete.
    if ($msg -match '^prompt request: (.*)$') {
        $req = $Matches[1]
        $j = $req.IndexOf('<|im_end|>')
        if ($j -ge 0) { $req = $req.Substring(0, $j) }
        $req = ($req -replace '<\|[^|]*\|>', ' ' -replace '</?think>', ' ' -replace '\s+', ' ').Trim()
        if ($req.Length -gt $Width) { $req = $req.Substring(0, $Width - 3) + '...' }
        if ($req) { $r.demande = $req }
        continue
    }
    # Fin du prompt (patch 0013) : la derniere demande est entre le dernier debut de message utilisateur et la fin de
    # ce message, balises de Qwen (<|im_start|>user ... <|im_end|>) ou de Gemma (<|turn>user ... <turn|>).
    if ($msg -match '^prompt tail: (.*)$' -and -not $r.demande) {
        $tail = $Matches[1]
        $found = $false
        foreach ($tag in @(@('<|im_start|>user', '<|im_end|>'), @('<|turn>user', '<turn|>'))) {
            $i = $tail.LastIndexOf($tag[0])
            if ($i -lt 0) { continue }
            $tail = $tail.Substring($i + $tag[0].Length)
            $j = $tail.IndexOf($tag[1])
            if ($j -ge 0) { $tail = $tail.Substring(0, $j) }
            $found = $true
            break
        }
        if (-not $found) { $tail = '...' + $tail }
        $tail = ($tail -replace '<\|[^|]*\|>', ' ' -replace '<\|?turn\|?>', ' ' -replace '<bos>', ' ' -replace '</?think>', ' ' -replace '\s+', ' ').Trim()
        if ($tail.Length -gt $Width) { $tail = $tail.Substring(0, $Width - 3) + '...' }
        $r.demande = $tail
        continue
    }
    if ($msg -match 'restored context checkpoint .*n_past = (\d+)') { $r.comment = (@($r.comment, "point de reprise a $($Matches[1])") | Where-Object { $_ }) -join ', '; continue }
    if ($msg -match 'forcing full prompt re-processing') { $r.comment = (@($r.comment, 'relecture complete') | Where-Object { $_ }) -join ', '; continue }
    if ($msg -match '^prompt eval time =\s*([0-9.]+) ms /\s*(\d+) tokens') {
        $r.lecture_s = [math]::Round([double]::Parse($Matches[1], $inv) / 1000, 1)
        $r.lus = [int]$Matches[2]
        $r.repris = [math]::Max(0, $r.prompt - $r.lus)
        continue
    }
    if ($msg -match '^\s+eval time =\s*([0-9.]+) ms /\s*(\d+) tokens') {
        $r.generation_s = [math]::Round([double]::Parse($Matches[1], $inv) / 1000, 1)
        $r.generes = [int]$Matches[2]
        if ($r.generation_s -gt 0) { $r.tps = [math]::Round($r.generes / $r.generation_s, 1) }
        continue
    }
    if ($msg -match '^draft acceptance = ([0-9.]+)') { $r.acceptation = '{0} %' -f [math]::Round(100 * [double]::Parse($Matches[1], $inv)) }
}
if ($rows.Count -eq 0) { throw "Aucune requete trouvee dans $LogPath (serveur lance avec -lv 4 ?)" }

$shown = @($rows | Where-Object { $_.prompt -ge $MinTokens })
$shown | Format-Table tache, prompt, repris, lus, lecture_s, generes, generation_s, tps, acceptation, demande, comment -AutoSize | Out-String -Width 220 | Write-Host

# Measure-Object rend une somme vide quand aucune ligne ne correspond : [double] la ramene a 0.
$total = [double]($rows | Measure-Object lecture_s -Sum).Sum
$big = @($rows | Where-Object { $_.lus -ge 2000 })
$bigTime = [double]($big | Measure-Object lecture_s -Sum).Sum
Write-Host ("{0} requetes, {1:N0} s de lecture de prompt au total." -f $rows.Count, $total)
Write-Host ("{0} relectures de plus de 2 000 tokens : {1:N0} s." -f $big.Count, $bigTime)
$gen = [double]($rows | Measure-Object generes -Sum).Sum
$genTime = [double]($rows | Measure-Object generation_s -Sum).Sum
if ($genTime -gt 0) {
    Write-Host ("Generation : {0} tokens en {1:N0} s, soit {2:N1} t/s." -f $gen, $genTime, ($gen / $genTime))
}
Write-Host 'Lecture : repris = tokens deja calcules reutilises ; lus = tokens relus. Une nouvelle conversation devrait'
Write-Host '          reprendre tout le prompt systeme (quelques milliers de tokens) et ne lire que le message.'
