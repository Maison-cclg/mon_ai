param(
    [string]$Model = 'gemma',
    [int]$Reps = 2
)
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot\lib\Bonsai.psm1" -Force

$cfgPath = Join-Path (Get-BonsaiRoot) "config\$Model.json"
$cfg = Get-BonsaiConfig -Path $cfgPath
$logDir = Join-Path (Get-BonsaiRoot) 'build\bench-logs'
$outCsv = Join-Path (Get-BonsaiRoot) "bench\perf\$(Get-Date -Format 'yyyyMMdd-HHmm')-perf-bench.csv"
New-Item -ItemType Directory -Force (Split-Path $outCsv) | Out-Null

$key = [Environment]::GetEnvironmentVariable('BONSAI_API_KEY', 'User')
if (-not $key) { $key = $env:BONSAI_API_KEY }
if (-not $key) { throw "BONSAI_API_KEY non defini" }

$history = @(
    @{ role = "system"; content = "Tu es le coach nutritionnel de l'application Nutrizio. Tu analyses les apports alimentaires de l'utilisateur et proposes des ajustements personnalises. Tu tutoies l'utilisateur. Tu reponds en francais. Profil : homme, 35 ans, 80 kg, 178 cm, objectif perte de poids moderee. Objectifs macros quotidiens : 2000 kcal, 150g proteines, 200g glucides, 67g lipides." }
    @{ role = "user"; content = "Salut ! J'ai mange des oeufs brouilles ce matin avec du pain complet et un cafe. C'etait bien comme petit dejeuner ?" }
    @{ role = "assistant"; content = "Salut ! Oui c'est un bon debut de journee. Les oeufs t'apportent environ 12-14g de proteines et le pain complet des glucides complexes. Pour estimer plus precisement, combien d'oeufs as-tu pris et combien de tranches de pain ?" }
    @{ role = "user"; content = "2 oeufs et 2 tranches de pain. J'ai aussi mis un peu de beurre." }
    @{ role = "assistant"; content = "Parfait ! Voila l'estimation de ton petit dejeuner : 2 oeufs brouilles (~180 kcal, 12g prot, 1g gluc, 14g lip), 2 tranches pain complet (~160 kcal, 6g prot, 30g gluc, 2g lip), beurre ~10g (~75 kcal, 0g prot, 0g gluc, 8g lip). Total petit dejeuner : environ 415 kcal, 18g proteines, 31g glucides, 24g lipides. Tu es bien parti, il te reste 1585 kcal pour le dejeuner, la collation et le diner." }
    @{ role = "user"; content = "Super merci ! Pour le dejeuner j'ai pris une salade cesar avec du poulet grille dans un restaurant. Et en collation vers 16h une pomme et des amandes." }
    @{ role = "assistant"; content = "Bonne salade cesar ! Estimation dejeuner : salade cesar poulet grille (~550 kcal, 35g prot, 20g gluc, 35g lip). Collation : pomme (~80 kcal, 0g prot, 20g gluc, 0g lip) + 30g amandes (~180 kcal, 6g prot, 3g gluc, 16g lip). Total jour : ~1225 kcal, 59g prot, 74g gluc, 75g lip. Il te reste 775 kcal et surtout 91g de proteines a rattraper au diner." }
    @{ role = "user"; content = "OK qu'est-ce que tu me proposes pour le diner alors ? J'ai du poulet, du riz, des brocolis et des oeufs dans le frigo." }
)

$configs = @(
    @{ name = 'baseline';      flashAttn = $false; cacheTypeK = 'f16';  cacheTypeV = 'f16'  }
    @{ name = 'fa-only';       flashAttn = $true;  cacheTypeK = 'f16';  cacheTypeV = 'f16'  }
    @{ name = 'kv-q8';         flashAttn = $false; cacheTypeK = 'q8_0'; cacheTypeV = 'q8_0' }
    @{ name = 'fa+kv-q8';      flashAttn = $true;  cacheTypeK = 'q8_0'; cacheTypeV = 'q8_0' }
)

$results = @()

foreach ($test in $configs) {
    Write-Host "`n=== Configuration : $($test.name) ===" -ForegroundColor Cyan

    $cfgCopy = Get-Content $cfgPath -Raw | ConvertFrom-Json
    $cfgCopy | Add-Member -NotePropertyName 'flashAttn' -NotePropertyValue $test.flashAttn -Force
    $cfgCopy | Add-Member -NotePropertyName 'cacheTypeK' -NotePropertyValue $test.cacheTypeK -Force
    $cfgCopy | Add-Member -NotePropertyName 'cacheTypeV' -NotePropertyValue $test.cacheTypeV -Force

    $tmpCfg = Join-Path $env:TEMP "bonsai-bench-$($test.name).json"
    $cfgCopy | ConvertTo-Json -Depth 10 | Set-Content $tmpCfg -Encoding UTF8

    $testCfg = Get-BonsaiConfig -Path $tmpCfg
    $proc = Start-BonsaiServer -Config $testCfg -Backend $testCfg.backend -LogDir $logDir -ListenHost '127.0.0.1' -ApiKey $key
    try {
        Write-Host "  Chargement du modele..."
        if (-not (Wait-ServerReady -Process $proc -Port $testCfg.port)) {
            Write-Host "  ECHEC du demarrage !" -ForegroundColor Red
            Get-Content (Join-Path $logDir 'server.err.log') -Tail 10
            continue
        }
        Write-Host "  Serveur pret, lancement des tests ($Reps repetitions)..."

        $headers = @{ "Content-Type" = "application/json"; "Authorization" = "Bearer $key" }
        for ($rep = 1; $rep -le $Reps; $rep++) {
            $body = @{
                model = $testCfg.alias
                messages = $history
                max_tokens = 1024
                stream = $false
                temperature = 1.0
                reasoning_budget_tokens = 128
            } | ConvertTo-Json -Depth 10

            $sw = [Diagnostics.Stopwatch]::StartNew()
            $r = Invoke-RestMethod -Method Post -Uri "http://127.0.0.1:$($testCfg.port)/v1/chat/completions" -Headers $headers -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 300
            $sw.Stop()
            $tm = $r.timings

            $draftN = if ($tm.PSObject.Properties['draft_n']) { [int]$tm.draft_n } else { 0 }
            $draftAccepted = if ($tm.PSObject.Properties['draft_n_accepted']) { [int]$tm.draft_n_accepted } else { 0 }
            $acceptRate = if ($draftN -gt 0) { [math]::Round(100 * $draftAccepted / $draftN) } else { 0 }

            $row = [PSCustomObject]@{
                config          = $test.name
                rep             = $rep
                prompt_n        = [int]$tm.prompt_n
                prompt_ms       = [math]::Round($tm.prompt_ms)
                prompt_tps      = [math]::Round($tm.prompt_per_second, 1)
                gen_n           = [int]$tm.predicted_n
                gen_ms          = [math]::Round($tm.predicted_ms)
                gen_tps         = [math]::Round($tm.predicted_per_second, 1)
                wall_s          = [math]::Round($sw.Elapsed.TotalSeconds, 2)
                draft_n         = $draftN
                draft_accepted  = $draftAccepted
                accept_pct      = $acceptRate
                per_token_ms    = [math]::Round($tm.predicted_per_token_ms, 1)
            }
            $results += $row
            Write-Host "  [$rep/$Reps] gen=$($row.gen_tps) t/s, prompt=$($row.prompt_tps) t/s, accept=$($row.accept_pct)%, wall=$($row.wall_s)s"
        }
    } finally {
        Stop-BonsaiServer -Process $proc
        Start-Sleep -Seconds 2
    }
}

$results | Export-Csv -Path $outCsv -NoTypeInformation -Encoding UTF8
Write-Host "`n=== RESULTATS ===" -ForegroundColor Green
$results | Format-Table -AutoSize
Write-Host "CSV : $outCsv"
