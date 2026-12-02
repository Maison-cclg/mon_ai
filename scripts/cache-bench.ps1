param(
    [string[]]$Only = @(),
    [int]$SystemChars = 22000,
    [int]$SessionChars = 80000
)
# Rejoue la sequence de requetes d'OpenCode et mesure, pour chacune, les tokens du prompt repris du contexte
# deja calcule et le temps de lecture du reste :
#   A1  premiere requete : prompt systeme long + outils + message (tout est lu)
#   A2  suite de A avec un gros resultat d'outil (session longue : plus de 4 fois le prompt systeme)
#   T   requete annexe (titre de la conversation) avec un autre prompt systeme
#   A3  suite de A apres la requete annexe (doit reprendre A2)
#   T2  titre de la nouvelle conversation B
#   B1  nouvelle conversation avec le meme prompt systeme (doit reprendre le prompt systeme et les outils)
# Compare un seul slot (reglage actuel) et deux slots sur un cache commun (config 'slots').
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot\lib\Bonsai.psm1" -Force

$root = Get-BonsaiRoot
$base = Get-BonsaiConfig

$configs = @(
    @{ Name = 'un-slot';    Slots = 1 },
    @{ Name = 'deux-slots'; Slots = 2 }
)
if ($Only.Count -gt 0) { $configs = @($configs | Where-Object { $Only -contains $_.Name }) }

function Read-ProjectFile([string]$rel) { Get-Content -Raw -Path (Join-Path $root $rel) }
$fence = '```'
$spec = Read-ProjectFile 'docs\superpowers\specs\2026-10-11-bonsai-perf-design.md'
$system = "Tu es un agent de code qui travaille dans le depot de l'utilisateur. Regles et documentation du projet :`n`n" +
    $spec.Substring(0, [math]::Min($SystemChars, $spec.Length))
function New-Tool([string]$name, [string]$desc, [string[]]$params) {
    $props = @{}
    foreach ($p in $params) { $props[$p] = @{ type = 'string'; description = "Valeur de $p" } }
    @{ type = 'function'; function = @{ name = $name; description = $desc; parameters = @{ type = 'object'; properties = $props; required = $params } } }
}
$tools = @(
    (New-Tool 'read' 'Read a file from the local filesystem and return its content with line numbers.' @('filePath')),
    (New-Tool 'edit' 'Replace oldString with newString in the file at filePath. oldString must match the file exactly.' @('filePath', 'oldString', 'newString')),
    (New-Tool 'bash' 'Run a shell command in the project directory and return its output.' @('command', 'description')),
    (New-Tool 'grep' 'Search file contents with a regular expression and return matching lines.' @('pattern', 'path'))
)
$check = Read-ProjectFile 'scripts\check.ps1'
$dump = (Get-ChildItem (Join-Path $root 'scripts') -Recurse -Include *.ps1, *.psm1 | Sort-Object FullName |
    ForEach-Object { "== $($_.FullName.Substring($root.Length + 1))`n" + (Get-Content -Raw $_.FullName) }) -join "`n"
# Session plus longue que les scripts du projet : on les relit plusieurs fois (comme un agent qui relit ses fichiers).
$one = $dump
while ($dump.Length -lt $SessionChars) { $dump += "`n" + $one }
$dump = $dump.Substring(0, $SessionChars)
$u1 = "Voici scripts/check.ps1 :`n${fence}powershell`n$check`n$fence`nQue verifie ce script ?"
$a1 = 'Il pose quelques questions au modele et compare les reponses attendues. Je lis les autres scripts.'
$u2 = "Resultat de l outil read sur tous les scripts :`n$dump`nResume le role de chaque script."
$a2 = 'Chaque script prepare, mesure ou verifie une partie du serveur local.'
$u3 = 'Ajoute une question sur la capitale de la France dans check.ps1.'
$sysA = @{ role = 'system'; content = $system }
$title = @{ role = 'system'; content = 'You are a title generator. Output a short title for the conversation, nothing else.' }
$steps = @(
    @{ Name = 'A1'; Tools = $tools; Messages = @($sysA, @{ role = 'user'; content = $u1 }) },
    @{ Name = 'A2'; Tools = $tools; Messages = @($sysA, @{ role = 'user'; content = $u1 }, @{ role = 'assistant'; content = $a1 },
            @{ role = 'user'; content = $u2 }) },
    @{ Name = 'T'; Tools = $null; Messages = @($title, @{ role = 'user'; content = $u1.Substring(0, 400) }) },
    @{ Name = 'A3'; Tools = $tools; Messages = @($sysA, @{ role = 'user'; content = $u1 }, @{ role = 'assistant'; content = $a1 },
            @{ role = 'user'; content = $u2 }, @{ role = 'assistant'; content = $a2 }, @{ role = 'user'; content = $u3 }) },
    @{ Name = 'T2'; Tools = $null; Messages = @($title, @{ role = 'user'; content = 'Explique en une phrase le role de scripts/build.ps1.' }) },
    @{ Name = 'B1'; Tools = $tools; Messages = @($sysA, @{ role = 'user'; content = 'Explique en une phrase le role de scripts/build.ps1.' }) }
)

$outDir = Join-Path $root 'bench\cache'
New-Item -ItemType Directory -Force $outDir | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd-HHmm'
$csv = Join-Path $outDir "$stamp-cache-bench.csv"
$rows = @()

foreach ($c in $configs) {
    $cfg = $base | ConvertTo-Json -Depth 10 | ConvertFrom-Json
    $cfg | Add-Member -NotePropertyName slots -NotePropertyValue $c.Slots -Force
    $logDir = Join-Path $outDir "logs-$($c.Name)"
    Write-Host "== $($c.Name) : demarrage du serveur"
    $proc = Start-BonsaiServer -Config $cfg -Backend $cfg.backend -LogDir $logDir
    try {
        if (-not (Wait-ServerReady -Process $proc -Port $cfg.port)) {
            Get-Content (Join-Path $logDir 'server.err.log') -Tail 15
            Write-Host '   serveur non demarre, reglage ignore'
            continue
        }
        foreach ($s in $steps) {
            $body = @{ messages = $s.Messages; max_tokens = 32; stream = $false }
            if ($s.Tools) { $body.tools = $s.Tools }
            $json = $body | ConvertTo-Json -Depth 20
            $sw = [Diagnostics.Stopwatch]::StartNew()
            $r = Invoke-RestMethod -Method Post -Uri "http://127.0.0.1:$($cfg.port)/v1/chat/completions" `
                -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($json)) -TimeoutSec 1800
            $sw.Stop()
            $tm = $r.timings
            $row = [pscustomobject]@{
                reglage = $c.Name; requete = $s.Name
                prompt = [int]$tm.cache_n + [int]$tm.prompt_n; repris = [int]$tm.cache_n; lus = [int]$tm.prompt_n
                lecture_s = [math]::Round([double]$tm.prompt_ms / 1000, 2); total_s = [math]::Round($sw.Elapsed.TotalSeconds, 2)
            }
            $rows += $row
            Write-Host ("   {0,-3} prompt {1,6}  repris {2,6}  lus {3,6}  lecture {4,6} s  total {5,6} s" -f `
                $s.Name, $row.prompt, $row.repris, $row.lus, $row.lecture_s, $row.total_s)
        }
    } finally {
        Stop-BonsaiServer -Process $proc
        $rows | Export-Csv -Path $csv -NoTypeInformation -Encoding ASCII
    }
    Start-Sleep -Seconds 3
}

Write-Host ''
Write-Host 'Attendu : A2 et A3 ne lisent que leur nouveau message ; B1 reprend le prompt systeme et les outils'
Write-Host '          et ne lit que sa question (quelques dizaines de tokens).'
Write-Host "Detail : $csv"
Write-Host "Journaux : $outDir\logs-*\server.err.log (scripts\cache-report.ps1 -LogPath ... pour le detail)"
