Set-StrictMode -Version 2.0

$script:Root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$script:GpuBackends = @('vulkan', 'hip')

function Get-BonsaiRoot { $script:Root }

function Get-BonsaiConfig {
    param([string]$Path = (Join-Path $script:Root 'config\bonsai.json'))
    if (-not (Test-Path $Path)) { throw "Config introuvable : $Path" }
    $c = Get-Content $Path -Raw | ConvertFrom-Json
    $runtime = if ($c.PSObject.Properties['runtime']) { $c.runtime } else { 'llama' }
    if ($runtime -eq 'sd') {
        foreach ($k in 'modelPath', 'backend', 'alias') {
            if ($null -eq $c.PSObject.Properties[$k]) { throw "Cle manquante dans la config : $k" }
        }
        if (-not (Test-Path $c.modelPath)) { throw "Modele diffusion introuvable : $($c.modelPath)" }
        return $c
    }
    $mode = if ($c.PSObject.Properties['mode']) { $c.mode } else { 'chat' }
    if ($mode -eq 'translate') {
        # Modele de traduction specialise (ex. MADLAD-400) : pas de fork ni de profil de reflexion.
        foreach ($k in 'modelPath', 'backend', 'ctxSize', 'port', 'alias') {
            if ($null -eq $c.PSObject.Properties[$k]) { throw "Cle manquante dans la config : $k" }
        }
        if (-not (Test-Path $c.modelPath)) { throw "Modele introuvable : $($c.modelPath)" }
        return $c
    }
    foreach ($k in 'modelPath', 'backend', 'ctxSize', 'port', 'alias', 'reasoningEffort', 'sampling', 'devices', 'fork') {
        if ($null -eq $c.PSObject.Properties[$k]) { throw "Cle manquante dans la config : $k" }
    }
    if (-not (Test-Path $c.modelPath)) { throw "Modele introuvable : $($c.modelPath)" }
    if ($c.PSObject.Properties['mmprojPath'] -and $c.mmprojPath -and -not (Test-Path $c.mmprojPath)) {
        throw "Projecteur de vision introuvable : $($c.mmprojPath)"
    }
    $c
}

function Get-BackendExe {
    param([Parameter(Mandatory)][string]$Backend)
    Join-Path $script:Root "build\$Backend\bin\llama-server.exe"
}

function Get-ServerArgs {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][ValidateSet('cpu', 'vulkan', 'hip')][string]$Backend,
        [int]$CtxSize = 0,
        [string]$ListenHost = '127.0.0.1'
    )
    if ($CtxSize -le 0) { $CtxSize = [int]$Config.ctxSize }
    $ngl = 0
    if ($script:GpuBackends -contains $Backend) { $ngl = 99 }
    $s = $Config.sampling
    $np = 1
    if ($Config.PSObject.Properties['slots'] -and [int]$Config.slots -gt 1) { $np = [int]$Config.slots }
    $a = @(
        '-m', ('"' + $Config.modelPath + '"'),
        '-c', $CtxSize, '-ngl', $ngl, '-np', $np,
        '--host', $ListenHost, '--port', $Config.port,
        '--jinja', '--alias', $Config.alias, '-lv', 4, '--cors-origins', 'localhost',
        '--temp', $s.temp, '--top-p', $s.topP, '--top-k', $s.topK, '--min-p', $s.minP
    )
    # Effort de reflexion lu par le modele de conversation de Bonsai ; vide pour un modele qui ne le connait pas.
    if ($Config.reasoningEffort) { $a += @('--reasoning-effort', $Config.reasoningEffort) }
    $dev = $Config.devices.$Backend
    if ($dev) { $a += @('--device', $dev) }
    # Plusieurs slots : les requetes annexes d'OpenCode (titre de la conversation) prennent un autre slot au lieu
    # d'ecraser le contexte de la conversation. Cache KV commun (chaque slot garde tout le contexte), sans vider
    # les slots inactifs a chaque requete.
    if ($np -gt 1) { $a += @('--kv-unified', '--no-cache-idle-slots') }
    # Flash attention : reduit les lectures memoire sur l'attention, surtout utile pour les longs contextes.
    if ($Config.PSObject.Properties['flashAttn'] -and $Config.flashAttn) { $a += @('-fa', 'on') }
    # Quantification du cache KV (q8_0 divise par ~2 la taille du cache, q4_0 par ~4).
    if ($Config.PSObject.Properties['cacheTypeK'] -and $Config.cacheTypeK) { $a += @('-ctk', $Config.cacheTypeK) }
    if ($Config.PSObject.Properties['cacheTypeV'] -and $Config.cacheTypeV) { $a += @('-ctv', $Config.cacheTypeV) }
    # Plafond de reflexion : au-dela, le serveur force la reponse (evite les boucles de reflexion).
    if ($Config.PSObject.Properties['reasoningBudget'] -and $Config.reasoningBudget -gt 0) {
        $a += @('--reasoning-budget', $Config.reasoningBudget,
            '--reasoning-budget-message', '"I have thought enough. I must now write the final answer."')
    }
    # Projecteur de vision (images dans les messages), pour un modele qui en a un (Gemma 4).
    if ($Config.PSObject.Properties['mmprojPath'] -and $Config.mmprojPath) {
        $a += @('--mmproj', ('"' + $Config.mmprojPath + '"'))
    }
    # Interface de test (ui\index.html) servie a la place de l'interface integree.
    if ($Config.PSObject.Properties['uiPath'] -and $Config.uiPath) {
        $a += @('--path', ('"' + (Join-Path $script:Root $Config.uiPath) + '"'))
    }
    # Decodage speculatif sans modele brouillon : plusieurs tokens verifies par passe sur les poids.
    if ($Config.PSObject.Properties['specType'] -and $Config.specType) {
        $a += @('--spec-type', $Config.specType)
        # Reglages fins du mode retenu (taille du motif cherche, longueur du brouillon...), voir scripts\spec-bench.ps1.
        if ($Config.PSObject.Properties['specArgs'] -and $Config.specArgs) { $a += @($Config.specArgs) }
    }
    $a | ForEach-Object { "$_" }
}

function Get-SdServerExe {
    param([Parameter(Mandatory)]$Config)
    if ($Config.PSObject.Properties['sdServerExe'] -and $Config.sdServerExe) { return $Config.sdServerExe }
    Join-Path $script:Root "build\sd-$($Config.backend)\bin\sd-server.exe"
}

function Get-SdServerArgs {
    param(
        [Parameter(Mandatory)]$Config,
        [string]$ListenHost = '0.0.0.0'
    )
    $sd = $Config.sd
    $port = if ($Config.PSObject.Properties['sdPort'] -and $Config.sdPort) { $Config.sdPort } elseif ($Config.PSObject.Properties['port'] -and $Config.port) { $Config.port } else { 8080 }
    $a = @(
        '--diffusion-model', ('"' + $Config.modelPath + '"'),
        '--listen-ip', $ListenHost,
        '--listen-port', $port,
        '--backend', $Config.backend
    )
    if ($Config.vaePath -and (Test-Path $Config.vaePath)) { $a += @('--vae', ('"' + $Config.vaePath + '"')) }
    if ($Config.PSObject.Properties['llmPath'] -and $Config.llmPath -and (Test-Path $Config.llmPath)) {
        $a += @('--llm', ('"' + $Config.llmPath + '"'))
    } else {
        if ($Config.clipLPath -and (Test-Path $Config.clipLPath)) { $a += @('--clip_l', ('"' + $Config.clipLPath + '"')) }
        if ($Config.t5xxlPath -and (Test-Path $Config.t5xxlPath)) { $a += @('--t5xxl', ('"' + $Config.t5xxlPath + '"')) }
    }
    if ($Config.PSObject.Properties['llmVisionPath'] -and $Config.llmVisionPath -and (Test-Path $Config.llmVisionPath)) {
        $a += @('--llm_vision', ('"' + $Config.llmVisionPath + '"'))
    }
    if ($sd.clipOnCpu) { $a += @('--backend', 'te=cpu') }
    if ($sd.PSObject.Properties['sigmas'] -and $sd.sigmas) { $a += @('--sigmas', $sd.sigmas) }
    if ($sd.PSObject.Properties['flowShift'] -and $sd.flowShift) { $a += @('--flow-shift', $sd.flowShift) }
    $a += @('--flash-attn', 'on', '--vae-tiling')
    $a | ForEach-Object { "$_" }
}

function Start-SdServer {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$LogDir,
        [string]$ListenHost = '0.0.0.0'
    )
    $exe = Get-SdServerExe -Config $Config
    if (-not (Test-Path $exe)) { throw "Binaire sd-server absent : $exe (telecharger depuis les releases GitHub)" }
    $a = Get-SdServerArgs -Config $Config -ListenHost $ListenHost
    $outLog = Join-Path $LogDir 'sd-server.out.log'
    $errLog = Join-Path $LogDir 'sd-server.err.log'
    Start-Process -FilePath $exe -ArgumentList $a -WindowStyle Hidden `
        -RedirectStandardOutput $outLog -RedirectStandardError $errLog -PassThru
}

function Wait-SdServerReady {
    param(
        [Parameter(Mandatory)][Diagnostics.Process]$Process,
        [Parameter(Mandatory)][int]$Port,
        [int]$TimeoutSec = 300
    )
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $TimeoutSec) {
        if ($Process.HasExited) { return $false }
        try {
            $r = Invoke-WebRequest -UseBasicParsing -Uri "http://127.0.0.1:$Port/" -TimeoutSec 2
            if ($r.StatusCode -eq 200) { return $true }
        } catch { }
        Start-Sleep -Milliseconds 1000
    }
    $false
}

function Get-BenchExe {
    param([Parameter(Mandatory)][string]$Backend)
    Join-Path $script:Root "build\$Backend\bin\llama-bench.exe"
}

function Get-ProfileArgs {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][ValidateSet('cpu', 'vulkan', 'hip')][string]$Backend,
        [int[]]$Depths = @(0, 4096, 16384, 49152),
        [int]$PromptTokens = 512,
        [int]$GenTokens = 128,
        [int]$Repetitions = 3,
        [ValidateSet('on', 'off', 'auto')][string]$FlashAttn = 'auto',
        [string]$CacheType = 'f16',
        [int[]]$UBatch = @()
    )
    $ngl = 0
    if ($script:GpuBackends -contains $Backend) { $ngl = 99 }
    $a = @(
        '-m', ('"' + $Config.modelPath + '"'),
        '-ngl', $ngl, '-p', $PromptTokens, '-n', $GenTokens,
        '-d', ($Depths -join ','), '-r', $Repetitions,
        '-fa', $FlashAttn, '-ctk', $CacheType, '-ctv', $CacheType, '-o', 'csv', '--progress'
    )
    # Taille des lots de lecture : llama-bench mesure chaque valeur de la liste ; -b doit la contenir.
    if ($UBatch.Count -gt 0) {
        $max = ($UBatch | Measure-Object -Maximum).Maximum
        $a += @('-ub', ($UBatch -join ','), '-b', [math]::Max(2048, $max))
    }
    $dev = $Config.devices.$Backend
    if ($dev) { $a += @('-dev', $dev) }
    $a | ForEach-Object { "$_" }
}

function Get-OffloadInfo {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$LogText)
    $m = [regex]::Match($LogText, 'offloaded (\d+)/(\d+) layers to GPU')
    if (-not $m.Success) { return $null }
    @{ Offloaded = [int]$m.Groups[1].Value; Total = [int]$m.Groups[2].Value }
}

function Test-PortFree {
    param([Parameter(Mandatory)][int]$Port)
    $l = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::Loopback, $Port)
    try { $l.Start(); $l.Stop(); $true } catch { $false }
}

function Select-BestRow {
    param([Parameter(Mandatory)][object[]]$Rows, [int]$MinFreeMB = 1024)
    $ok = @($Rows | Where-Object {
            $script:GpuBackends -contains $_.backend -and
            "$($_.loaded)" -eq 'True' -and "$($_.spill)" -eq 'False' -and
            [int]$_.layers_offloaded -eq [int]$_.layers_total -and
            [double]$_.vram_free_mb -ge $MinFreeMB
        })
    if ($ok.Count -eq 0) { return $null }
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $best = $ok | Sort-Object { [double]::Parse("$($_.gen_tps)", $inv) } -Descending | Select-Object -First 1
    $ok | Where-Object { $_.backend -eq $best.backend } |
        Sort-Object { [int]$_.ctx } -Descending | Select-Object -First 1
}

function Get-ServerEnv {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][ValidateSet('cpu', 'vulkan', 'hip')][string]$Backend
    )
    $e = @{}
    if ($Backend -eq 'hip') {
        # Noyau WMMA pour les tetes de 256 (patches 0001, 0003, 0005) ; sans effet sur un binaire non patche.
        $on = $Config.PSObject.Properties['hipWmmaD256'] -and $Config.hipWmmaD256
        $e['GGML_HIP_FATTN_WMMA_D256'] = if ($on) { '1' } else { '0' }
    }
    $e
}

function Start-BonsaiServer {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$Backend,
        [Parameter(Mandatory)][string]$LogDir,
        [int]$CtxSize = 0,
        [string]$ListenHost = '127.0.0.1',
        [string]$ApiKey = ''
    )
    $exe = Get-BackendExe -Backend $Backend
    if (-not (Test-Path $exe)) { throw "Binaire absent : $exe (lancer scripts\build.ps1 -Backend $Backend)" }
    if (-not (Test-PortFree -Port $Config.port)) { throw "Port $($Config.port) deja utilise : arreter l'autre serveur ou changer 'port' dans la config" }
    if ($Backend -eq 'hip') {
        if (-not $env:HIP_PATH) { throw 'HIP_PATH non defini : SDK ROCm absent' }
        $bin = Join-Path $env:HIP_PATH 'bin'
        if ($env:PATH -notlike "*$bin*") { $env:PATH = "$bin;$env:PATH" }
    }
    New-Item -ItemType Directory -Force $LogDir | Out-Null
    $a = Get-ServerArgs -Config $Config -Backend $Backend -CtxSize $CtxSize -ListenHost $ListenHost
    $srvEnv = Get-ServerEnv -Config $Config -Backend $Backend
    foreach ($k in $srvEnv.Keys) { Set-Item -Path "Env:$k" -Value $srvEnv[$k] }
    # Cle d'API transmise par l'environnement (LLAMA_API_KEY) plutot que sur la ligne de commande, visible des autres processus.
    if ($ApiKey) { $env:LLAMA_API_KEY = $ApiKey } else { Remove-Item Env:LLAMA_API_KEY -ErrorAction SilentlyContinue }
    Start-Process -FilePath $exe -ArgumentList $a -PassThru -WindowStyle Hidden `
        -RedirectStandardError (Join-Path $LogDir 'server.err.log') `
        -RedirectStandardOutput (Join-Path $LogDir 'server.out.log')
}

function Wait-ServerReady {
    param(
        [Parameter(Mandatory)][Diagnostics.Process]$Process,
        [Parameter(Mandatory)][int]$Port,
        [int]$TimeoutSec = 600
    )
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $TimeoutSec) {
        if ($Process.HasExited) { return $false }
        try {
            $r = Invoke-WebRequest -UseBasicParsing -Uri "http://127.0.0.1:$Port/health" -TimeoutSec 2
            if ($r.StatusCode -eq 200) { return $true }
        } catch { }
        Start-Sleep -Milliseconds 500
    }
    $false
}

function Stop-BonsaiServer {
    param([Parameter(Mandatory)][Diagnostics.Process]$Process)
    if (-not $Process.HasExited) {
        Stop-Process -Id $Process.Id -Force
        $Process.WaitForExit(10000) | Out-Null
    }
}

function Invoke-BonsaiChat {
    param(
        [Parameter(Mandatory)][int]$Port,
        [Parameter(Mandatory)][string]$Prompt,
        [int]$MaxTokens = 4096,
        [double]$Temperature = 0,
        [int]$Seed = 42
    )
    $body = @{
        messages = @(@{ role = 'user'; content = $Prompt })
        max_tokens = $MaxTokens; temperature = $Temperature; seed = $Seed; stream = $false
    } | ConvertTo-Json -Depth 5
    Invoke-RestMethod -Method Post -Uri "http://127.0.0.1:$Port/v1/chat/completions" `
        -ContentType 'application/json' -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 1800
}

function Get-GpuMemoryMB {
    $s = (Get-Counter '\GPU Adapter Memory(*)\Dedicated Usage', '\GPU Adapter Memory(*)\Shared Usage').CounterSamples
    $d = ($s | Where-Object { $_.Path -like '*dedicated usage' } | Measure-Object CookedValue -Sum).Sum
    $h = ($s | Where-Object { $_.Path -like '*shared usage' } | Measure-Object CookedValue -Sum).Sum
    @{ Dedicated = $d / 1MB; Shared = $h / 1MB }
}

function Get-GpuTotalMB {
    $k = 'HKLM:\SYSTEM\ControlSet001\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}'
    $max = 0
    Get-ChildItem $k -ErrorAction SilentlyContinue | ForEach-Object {
        $p = Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue
        if ($p -and $p.PSObject.Properties['HardwareInformation.qwMemorySize']) {
            $v = [double]$p.'HardwareInformation.qwMemorySize'
            if ($v -gt $max) { $max = $v }
        }
    }
    if ($max -le 0) { throw 'Taille de VRAM introuvable dans le registre' }
    $max / 1MB
}

Export-ModuleMember -Function *-*
