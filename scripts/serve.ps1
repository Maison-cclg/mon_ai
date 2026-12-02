param(
    # Ecoute sur le reseau local (applications dans Docker, WSL ou sur une autre machine), protege par la cle
    # d'API de la variable d'environnement BONSAI_API_KEY. Sans -Lan : ecoute locale seulement, sans cle.
    [switch]$Lan,
    # Autre modele : config\<nom>.json (par exemple -Model gemma). Sans -Model : menu interactif.
    [string]$Model = ''
)
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot\lib\Bonsai.psm1" -Force

# --- Selection du modele ---
if (-not $Model) {
    $models = @(
        @{ Key = '1'; Name = 'bonsai';     File = 'bonsai.json';      Desc = 'Bonsai 27B  - Code (PTQ1_0 + MTP)' }
        @{ Key = '2'; Name = 'gemma';      File = 'gemma.json';       Desc = 'Gemma 4 12B - Conversations (QAT Q4_0 + MTP)' }
        @{ Key = '3'; Name = 'katcoder';   File = 'katcoder.json';    Desc = 'KAT-Coder V2.5 - Code (APEX-I-Mini + MTP)' }
        @{ Key = '4'; Name = 'madlad-400'; File = 'madlad-400.json';  Desc = 'MADLAD-400 10B - Traduction (200+ langues)' }
    )

    Write-Host ''
    Write-Host '  Quel modele lancer ?' -ForegroundColor Cyan
    Write-Host ''
    foreach ($m in $models) {
        $configPath = Join-Path (Get-BonsaiRoot) "config\$($m.File)"
        $exists = Test-Path $configPath
        $tag = if ($exists) { '' } else { ' [config manquante]' }
        Write-Host "    $($m.Key)) $($m.Desc)$tag"
    }
    Write-Host ''
    $choice = Read-Host '  Choix (1/2/3/4)'

    $selected = $models | Where-Object { $_.Key -eq $choice }
    if (-not $selected) {
        throw "Choix invalide : '$choice'. Attendu : 1, 2, 3 ou 4."
    }

    $Model = $selected.Name
    Write-Host ''
    Write-Host "  -> $($selected.Desc)" -ForegroundColor Green
    Write-Host ''
}

$cfg = Get-BonsaiConfig -Path (Join-Path (Get-BonsaiRoot) "config\$Model.json")
$logDir = Join-Path (Get-BonsaiRoot) 'build\serve-logs'
$listen = '127.0.0.1'
$key = ''
if ($Lan) {
    $key = $env:BONSAI_API_KEY
    # Une variable creee avec SetEnvironmentVariable(..., 'User') n'apparait que dans les terminaux ouverts apres.
    if (-not $key) { $key = [Environment]::GetEnvironmentVariable('BONSAI_API_KEY', 'User') }
    if (-not $key) {
        throw ("-Lan ouvre le serveur au reseau local : definir d'abord une cle, par exemple`n" +
            "  [Environment]::SetEnvironmentVariable('BONSAI_API_KEY', [guid]::NewGuid().ToString('N'), 'User')`n" +
            "puis rouvrir le terminal.")
    }
    $listen = '0.0.0.0'
}
$proc = Start-BonsaiServer -Config $cfg -Backend $cfg.backend -LogDir $logDir -ListenHost $listen -ApiKey $key
try {
    Write-Host "Chargement du modele ($($cfg.backend), contexte $($cfg.ctxSize))..."
    if (-not (Wait-ServerReady -Process $proc -Port $cfg.port)) {
        Get-Content (Join-Path $logDir 'server.err.log') -Tail 20
        throw "Le serveur n'a pas demarre, journal : $logDir\server.err.log"
    }
    if ($cfg.backend -ne 'cpu') {
        $off = Get-OffloadInfo -LogText (Get-Content (Join-Path $logDir 'server.err.log') -Raw)
        if ($null -eq $off -or $off.Offloaded -ne $off.Total) { throw 'Le modele n est pas entierement sur le GPU' }
    }
    Write-Host ''
    Write-Host '=== SERVEUR PRET ===' -ForegroundColor Green
    Write-Host "API : http://127.0.0.1:$($cfg.port)/v1  (modele '$($cfg.alias)', fichier $(Split-Path -Leaf $cfg.modelPath))"
    if ($Lan) {
        $ips = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' } | ForEach-Object { $_.IPAddress })
        foreach ($ip in $ips) { Write-Host "Reseau : http://$($ip):$($cfg.port)/v1  (cle d'API : variable BONSAI_API_KEY)" }
    }
    Write-Host 'Ctrl+C pour arreter'
    if ($cfg.PSObject.Properties['uiPath'] -and $cfg.uiPath) {
        $page = ''
        try { $page = (Invoke-WebRequest -UseBasicParsing -Uri "http://127.0.0.1:$($cfg.port)/index.html" -TimeoutSec 5).Content } catch { }
        if ($page -match 'Bonsai local') { Write-Host "Interface de test : http://127.0.0.1:$($cfg.port)/index.html" }
        else { Write-Host "ATTENTION : le serveur ne sert pas $($cfg.uiPath)\index.html (binaire sans --path ?)" }
    }
    $logFile = Join-Path $logDir 'server.err.log'
    $lastPos = (Get-Item $logFile).Length
    while (-not $proc.HasExited) {
        $size = (Get-Item $logFile).Length
        if ($size -gt $lastPos) {
            $fs = [IO.FileStream]::new($logFile, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
            try {
                $fs.Position = $lastPos
                $sr = [IO.StreamReader]::new($fs)
                $text = $sr.ReadToEnd()
                if ($text) { Write-Host $text -NoNewline }
                $lastPos = $fs.Position
            } finally { $fs.Close() }
        }
        Start-Sleep -Milliseconds 200
    }
    $size = (Get-Item $logFile).Length
    if ($size -gt $lastPos) {
        $fs = [IO.FileStream]::new($logFile, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        try {
            $fs.Position = $lastPos
            $sr = [IO.StreamReader]::new($fs)
            $text = $sr.ReadToEnd()
            if ($text) { Write-Host $text -NoNewline }
        } finally { $fs.Close() }
    }
} finally {
    Stop-BonsaiServer -Process $proc
}
