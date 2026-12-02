param(
    [int]$Port = 8081,
    [string]$ListenHost = '0.0.0.0'
)
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot\lib\Bonsai.psm1" -Force

$root = Get-BonsaiRoot
$configDir = Join-Path $root 'config'
$logDir = Join-Path $root 'build\serve-logs'
$script:currentProc = $null
$script:currentModel = $null
$script:currentRuntime = $null   # 'llama' ou 'sd'
$script:currentConfig = $null    # config complete pour sd (pas de process persistant)
$script:tailJob = $null
$script:imgDir = Join-Path $root 'build\images'
New-Item -ItemType Directory -Force $script:imgDir | Out-Null

function Log {
    param([string]$Msg, [string]$Color = 'White')
    $ts = Get-Date -Format 'HH:mm:ss'
    Write-Host "[$ts] $Msg" -ForegroundColor $Color
}

function Stop-LogTail {
    if ($script:tailJob) {
        $script:tailJob | Stop-Job -PassThru | Remove-Job -Force -ErrorAction SilentlyContinue
        $script:tailJob = $null
    }
}

function Start-LogTail {
    Stop-LogTail
    $errLog = Join-Path $logDir 'server.err.log'
    $script:tailJob = Start-Job -ScriptBlock {
        param($path)
        if (-not (Test-Path $path)) { Start-Sleep -Seconds 2 }
        Get-Content $path -Wait -Tail 0
    } -ArgumentList $errLog
}

function Get-ModelList {
    $configs = Get-ChildItem $configDir -Filter '*.json' | ForEach-Object {
        try {
            $c = Get-Content $_.FullName -Raw | ConvertFrom-Json
            $runtime = if ($c.PSObject.Properties['runtime']) { $c.runtime } else { 'llama' }
            $modelFile = if ($c.modelPath) { Split-Path -Leaf $c.modelPath } else { '?' }
            $exists = $c.modelPath -and (Test-Path $c.modelPath)
            $ord = if ($c.PSObject.Properties['order']) { $c.order } else { 99 }
            $desc = if ($c.PSObject.Properties['description']) { $c.description } else { '' }
            if ($runtime -eq 'sd') {
                $sdExe = Get-SdServerExe -Config $c
                $exeOk = Test-Path $sdExe
                @{
                    name        = $_.BaseName
                    alias       = $c.alias
                    file        = $modelFile
                    runtime     = 'sd'
                    backend     = $c.backend
                    available   = $exists -and $exeOk
                    width       = $c.sd.width
                    height      = $c.sd.height
                    steps       = $c.sd.steps
                    cfgScale    = $c.sd.cfgScale
                    refMode     = [bool]($c.sd.PSObject.Properties['refMode'] -and $c.sd.refMode)
                    order       = $ord
                    description = $desc
                }
            } else {
                $mode = if ($c.PSObject.Properties['mode']) { $c.mode } else { 'chat' }
                @{
                    name        = $_.BaseName
                    alias       = $c.alias
                    file        = $modelFile
                    runtime     = 'llama'
                    mode        = $mode
                    ctx         = $c.ctxSize
                    backend     = $c.backend
                    available   = $exists
                    order       = $ord
                    description = $desc
                }
            }
        } catch { }
    }
    $configs | Sort-Object { if ($_.order) { $_.order } else { 99 } }
}

function Stop-PortProcess {
    param([int]$Port)
    $conns = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue
    foreach ($c in $conns) {
        $p = Get-Process -Id $c.OwningProcess -ErrorAction SilentlyContinue
        if ($p -and -not $p.HasExited) {
            Log "Arret du process orphelin sur port $Port : $($p.Name) (PID $($p.Id))" Yellow
            try { $p.Kill(); $p.WaitForExit(3000) } catch { }
        }
    }
}

function Stop-CurrentModel {
    Stop-LogTail
    if ($script:currentProc -and -not $script:currentProc.HasExited) {
        Stop-BonsaiServer -Process $script:currentProc
        Start-Sleep -Milliseconds 500
    }
    $script:currentProc = $null
}

function Start-Model {
    param([string]$Name)
    $cfgPath = Join-Path $configDir "$Name.json"
    if (-not (Test-Path $cfgPath)) { return @{ ok = $false; error = "Config '$Name' introuvable" } }

    Stop-CurrentModel

    $cfg = Get-BonsaiConfig -Path $cfgPath
    $runtime = if ($cfg.PSObject.Properties['runtime']) { $cfg.runtime } else { 'llama' }
    $mode = if ($cfg.PSObject.Properties['mode']) { $cfg.mode } else { 'chat' }

    try {
        if ($runtime -eq 'sd') {
            $listen = '0.0.0.0'
            $sdPort = if ($cfg.PSObject.Properties['sdPort'] -and $cfg.sdPort) { $cfg.sdPort } else { $cfg.port }
            $exe = Get-SdServerExe -Config $cfg
            if (-not (Test-Path $exe)) {
                return @{ ok = $false; error = "Binaire sd-server introuvable : $exe" }
            }
            Stop-PortProcess -Port $sdPort
            Log "Demarrage sd-server pour $Name sur port $sdPort..." Yellow
            $script:currentProc = Start-SdServer -Config $cfg -LogDir $logDir -ListenHost $listen
            $script:currentModel = $Name
            $script:currentRuntime = 'sd'
            $script:currentConfig = $cfg
            $ready = Wait-SdServerReady -Process $script:currentProc -Port $sdPort
            if (-not $ready) {
                return @{ ok = $false; error = "sd-server n'a pas demarre dans les temps" }
            }
            Start-LogTail
            Log "sd-server $Name pret sur port $sdPort" Green
            $refMode = if ($cfg.sd.PSObject.Properties['refMode'] -and $cfg.sd.refMode) { $true } else { $false }
            return @{ ok = $true; model = $Name; alias = $cfg.alias; runtime = 'sd'; width = $cfg.sd.width; height = $cfg.sd.height; steps = $cfg.sd.steps; cfgScale = $cfg.sd.cfgScale; refMode = $refMode }
        }

        if ($mode -eq 'translate') {
            # Madlad-400 : pas de serveur persistant, on lance llama-completion en CLI a chaque requete
            $script:currentProc = $null
            $script:currentModel = $Name
            $script:currentRuntime = 'llama'
            $script:currentConfig = $cfg
            Log "Modele translate $Name charge (CLI)" Green
            return @{ ok = $true; model = $Name; alias = $cfg.alias; runtime = 'llama'; mode = 'translate'; ctx = $cfg.ctxSize }
        }

        # Chat : demarrage serveur llama
        $listen = '0.0.0.0'
        Stop-PortProcess -Port $cfg.port
        $key = [Environment]::GetEnvironmentVariable('BONSAI_API_KEY', 'User')
        $script:currentProc = Start-BonsaiServer -Config $cfg -Backend $cfg.backend -LogDir $logDir -ListenHost $listen -ApiKey $key
        $script:currentModel = $Name
        $script:currentRuntime = 'llama'
        $script:currentConfig = $cfg

        $ready = Wait-ServerReady -Process $script:currentProc -Port $cfg.port
        if (-not $ready) {
            return @{ ok = $false; error = "Le serveur n'a pas demarre dans les temps" }
        }
        Start-LogTail
        return @{ ok = $true; model = $Name; alias = $cfg.alias; runtime = 'llama'; mode = $mode; ctx = $cfg.ctxSize }
    } catch {
        return @{ ok = $false; error = $_.Exception.Message }
    }
}

# --- HTTP listener ---
$listener = [Net.HttpListener]::new()
$listenAddr = if ($ListenHost -eq '0.0.0.0') { '+' } else { $ListenHost }
$prefix = "http://${listenAddr}:${Port}/"
$listener.Prefixes.Add($prefix)
$listener.Start()

Write-Host ''
Log '=== MODEL MANAGER PRET ===' Green
Log "Ecoute sur $prefix"
Log 'Ctrl+C pour arreter'
Write-Host ''

[Console]::TreatControlCAsInput = $false
try {
    while ($listener.IsListening) {
        $async = $listener.BeginGetContext($null, $null)
        while (-not $async.AsyncWaitHandle.WaitOne(500)) {
            if ($script:tailJob) { Receive-Job $script:tailJob 2>$null | ForEach-Object { Write-Host $_ -ForegroundColor DarkGray } }
        }
        $ctx = $listener.EndGetContext($async)
        $req = $ctx.Request
        $res = $ctx.Response
        $res.ContentType = 'application/json; charset=utf-8'
        $res.Headers.Add('Access-Control-Allow-Origin', '*')
        $res.Headers.Add('Access-Control-Allow-Methods', 'GET, POST, OPTIONS')
        $res.Headers.Add('Access-Control-Allow-Headers', 'Content-Type, Authorization')

        $body = '{}'
        $path = $req.Url.AbsolutePath

        if ($req.HttpMethod -eq 'OPTIONS') {
            $res.StatusCode = 204
        }
        elseif ($path -eq '/models' -and $req.HttpMethod -eq 'GET') {
            $models = Get-ModelList
            $body = @{
                models  = $models
                current = $script:currentModel
                runtime = $script:currentRuntime
            } | ConvertTo-Json -Depth 5
        }
        elseif ($path -eq '/switch' -and $req.HttpMethod -eq 'POST') {
            $reader = [IO.StreamReader]::new($req.InputStream)
            $input = $reader.ReadToEnd() | ConvertFrom-Json
            $reader.Close()

            if (-not $input.model) {
                $res.StatusCode = 400
                $body = '{"ok":false,"error":"champ model manquant"}'
            } else {
                Log "Switch vers : $($input.model)..." Yellow
                $result = Start-Model -Name $input.model
                $body = $result | ConvertTo-Json -Depth 3
                if (-not $result.ok) { $res.StatusCode = 500 }
                else { Log "Modele $($input.model) pret !" Green }
            }
        }
        elseif ($path -eq '/unload' -and $req.HttpMethod -eq 'POST') {
            if ($script:currentProc -and -not $script:currentProc.HasExited) {
                Log "Dechargement de $($script:currentModel)..." Yellow
                Stop-CurrentModel
                $script:currentModel = $null
                $script:currentRuntime = $null
                $script:currentConfig = $null
                Log "Modele decharge." Green
                $body = '{"ok":true}'
            } else {
                $script:currentProc = $null
                $script:currentModel = $null
                $script:currentRuntime = $null
                $script:currentConfig = $null
                $body = '{"ok":true,"message":"aucun modele charge"}'
            }
        }
        elseif ($path -eq '/generate-image' -and $req.HttpMethod -eq 'POST') {
            if ($script:currentRuntime -ne 'sd' -or -not $script:currentConfig) {
                $res.StatusCode = 400
                $body = '{"ok":false,"error":"aucun modele image charge"}'
            } else {
                $reader = [IO.StreamReader]::new($req.InputStream)
                $input = $reader.ReadToEnd() | ConvertFrom-Json
                $reader.Close()
                if (-not $input.prompt) {
                    $res.StatusCode = 400
                    $body = '{"ok":false,"error":"champ prompt manquant"}'
                } else {
                    $sdPort = if ($script:currentConfig.PSObject.Properties['sdPort'] -and $script:currentConfig.sdPort) { $script:currentConfig.sdPort } else { $script:currentConfig.port }
                    $sd = $script:currentConfig.sd
                    $w = if ($input.width) { [int]$input.width } else { $sd.width }
                    $h = if ($input.height) { [int]$input.height } else { $sd.height }
                    $steps = if ($input.steps) { [int]$input.steps } else { $sd.steps }
                    $cfg_s = if ($input.cfg_scale) { [double]$input.cfg_scale } else { $sd.cfgScale }
                    $neg = if ($input.negative_prompt) { $input.negative_prompt } else { '' }
                    $sample = if ($sd.samplingMethod) { $sd.samplingMethod } else { 'euler' }
                    $hasRefImage = $input.PSObject.Properties['init_image'] -and $input.init_image
                    $isRefMode = $sd.PSObject.Properties['refMode'] -and $sd.refMode
                    $isImg2Img = $hasRefImage -and -not $isRefMode
                    $isRef = $hasRefImage -and $isRefMode
                    $strength = if ($input.PSObject.Properties['strength'] -and $input.strength) { [double]$input.strength } else { 0.7 }
                    $modeLabel = if ($isRef) { "ref-image (edit)" } elseif ($isImg2Img) { "img2img (strength=$strength)" } else { "txt2img" }
                    Log "Generation image ($modeLabel): $($input.prompt.Substring(0, [Math]::Min(60, $input.prompt.Length)))..." Yellow
                    try {
                        $sw = [Diagnostics.Stopwatch]::StartNew()
                        $payloadObj = @{
                            prompt        = $input.prompt
                            width         = $w
                            height        = $h
                            sample_params = @{ sample_steps = $steps }
                            seed          = -1
                        }
                        if ($neg) { $payloadObj['negative_prompt'] = $neg }
                        if ($cfg_s -and $cfg_s -ne 1) { $payloadObj['sample_params']['guidance'] = @{ txt_cfg = $cfg_s } }
                        if ($isRef) {
                            $payloadObj['ref_images'] = @($input.init_image)
                            $editCfg = if ($sd.PSObject.Properties['editCfgScale'] -and $sd.editCfgScale) { $sd.editCfgScale } else { $cfg_s }
                            $payloadObj['sample_params']['guidance'] = @{ txt_cfg = $editCfg }
                        } elseif ($isImg2Img) {
                            $payloadObj['init_image'] = $input.init_image
                            $payloadObj['strength'] = $strength
                        }
                        $payload = $payloadObj | ConvertTo-Json -Depth 4 -Compress
                        Log "Payload sd-server: $payload" DarkGray
                        $sdBase = "http://127.0.0.1:$sdPort"
                        $payloadBytes = [Text.Encoding]::UTF8.GetBytes($payload)
                        $jobResp = Invoke-RestMethod -Uri "$sdBase/sdcpp/v1/img_gen" `
                            -Method POST -ContentType 'application/json; charset=utf-8' -Body $payloadBytes -TimeoutSec 30
                        $jobId = $jobResp.id
                        if (-not $jobId) { throw "sd-server n'a pas retourne de job id" }
                        Log "Job $jobId lance, attente du resultat..." Cyan
                        $result = $null
                        for ($i = 0; $i -lt 600; $i++) {
                            Start-Sleep -Milliseconds 1000
                            $poll = Invoke-RestMethod -Uri "$sdBase/sdcpp/v1/jobs/$jobId" -TimeoutSec 10
                            if ($poll.status -eq 'completed' -or $poll.status -eq 'done') {
                                $result = $poll; break
                            } elseif ($poll.status -eq 'failed' -or $poll.status -eq 'error') {
                                throw "Job echoue : $($poll.error)"
                            }
                        }
                        $sw.Stop()
                        if (-not $result) { throw "Timeout: job $jobId non termine apres 600s" }
                        $b64 = $null
                        if ($result.PSObject.Properties['result'] -and $result.result.PSObject.Properties['images'] -and $result.result.images.Count -gt 0) {
                            $img = $result.result.images[0]
                            $b64 = if ($img -is [string]) { $img } else { $img.b64_json }
                        } elseif ($result.PSObject.Properties['images'] -and $result.images.Count -gt 0) {
                            $img = $result.images[0]
                            $b64 = if ($img -is [string]) { $img } else { $img.b64_json }
                        }
                        if (-not $b64) { throw "Reponse sd-server sans image (keys: $($result.PSObject.Properties.Name -join ','))" }
                        Log "Image generee en $([Math]::Round($sw.Elapsed.TotalSeconds, 1))s (${w}x${h})" Green
                        $body = @{
                            ok = $true
                            data = @(@{ b64_json = $b64 })
                            elapsed_s = $sw.Elapsed.TotalSeconds
                            width = $w
                            height = $h
                            steps = $steps
                        } | ConvertTo-Json -Depth 4 -Compress
                    } catch {
                        $res.StatusCode = 500
                        $body = @{ ok = $false; error = $_.Exception.Message } | ConvertTo-Json -Depth 2
                        Log "Erreur generation: $($_.Exception.Message)" Red
                    }
                }
            }
        }
        elseif ($path -eq '/translate' -and $req.HttpMethod -eq 'POST') {
            if ($script:currentRuntime -ne 'llama') {
                $res.StatusCode = 400
                $body = '{"ok":false,"error":"aucun modele texte charge"}'
            } else {
                $reader = [IO.StreamReader]::new($req.InputStream)
                $input = $reader.ReadToEnd() | ConvertFrom-Json
                $reader.Close()
                if (-not $input.text -or -not $input.target) {
                    $res.StatusCode = 400
                    $body = '{"ok":false,"error":"champs text et target requis"}'
                } else {
                    $cfgMode = if ($script:currentConfig -and $script:currentConfig.PSObject.Properties['mode']) { $script:currentConfig.mode } else { 'chat' }
                    $target = $input.target
                    Log "Traduction vers $target : $($input.text.Substring(0, [Math]::Min(60, $input.text.Length)))..." Yellow
                    try {
                        $sw = [Diagnostics.Stopwatch]::StartNew()
                        $translation = ''

                        $isStream = $input.PSObject.Properties['stream'] -and $input.stream

                        if ($cfgMode -eq 'translate') {
                            # MADLAD-400 (T5/encoder-decoder) : llama-completion en CLI par chunks
                            $exe = Join-Path $root "build\$($script:currentConfig.backend)\bin\llama-completion.exe"
                            if (-not (Test-Path $exe)) {
                                $exe = Join-Path $root "build\$($script:currentConfig.backend)\bin\llama-cli.exe"
                            }
                            $ngl = if ($script:currentConfig.backend -ne 'cpu') { 99 } else { 0 }
                            $ctxSize = if ($script:currentConfig.ctxSize) { $script:currentConfig.ctxSize } else { 1024 }
                            $cleanToken = { param($t) $t -replace '\[end of text\]', '' -replace '</s>', '' -replace '<pad>', '' -replace '<eos>', '' }

                            # Decoupage en chunks de ~1200 chars aux frontieres de phrases
                            $maxChunk = 500
                            $paragraphs = $input.text -split "(\r?\n)"
                            $chunks = [System.Collections.Generic.List[string]]::new()
                            $cur = ''
                            foreach ($para in $paragraphs) {
                                if ([string]::IsNullOrWhiteSpace($para)) {
                                    if ($cur) { $cur += $para }
                                    continue
                                }
                                if ($cur.Length + $para.Length -gt $maxChunk -and $cur) {
                                    $chunks.Add($cur)
                                    $cur = ''
                                }
                                if ($para.Length -gt $maxChunk) {
                                    if ($cur) { $chunks.Add($cur); $cur = '' }
                                    $sentences = [regex]::Split($para, '(?<=[.!?])\s+')
                                    foreach ($s in $sentences) {
                                        if ($cur.Length + $s.Length -gt $maxChunk -and $cur) {
                                            $chunks.Add($cur)
                                            $cur = ''
                                        }
                                        $cur += $(if ($cur) { ' ' } else { '' }) + $s
                                    }
                                } else {
                                    $cur += $para
                                }
                            }
                            if ($cur.Trim()) { $chunks.Add($cur) }
                            if ($chunks.Count -eq 0) { $chunks.Add($input.text.Trim()) }

                            $nChunks = $chunks.Count
                            Log "Traduction CLI en $nChunks chunk(s)" Cyan

                            if ($isStream) {
                                $res.ContentType = 'text/event-stream; charset=utf-8'
                                $res.SendChunked = $true
                                $res.Headers['Cache-Control'] = 'no-cache'
                                $writer = [IO.StreamWriter]::new($res.OutputStream, [Text.Encoding]::UTF8)
                                $writer.AutoFlush = $true

                                if ($nChunks -gt 1) {
                                    $pevt = @{ progress = "1/$nChunks" } | ConvertTo-Json -Compress
                                    $writer.Write("data: $pevt`n`n")
                                }

                                for ($ci = 0; $ci -lt $nChunks; $ci++) {
                                    $chunkText = $chunks[$ci].Trim()
                                    $nPredict = [Math]::Max(128, [Math]::Min(1024, $chunkText.Length * 2))
                                    $prompt = "<2$target> $chunkText"

                                    if ($ci -gt 0) {
                                        $sepEvt = @{ token = "`n`n" } | ConvertTo-Json -Compress
                                        $writer.Write("data: $sepEvt`n`n")
                                        if ($nChunks -gt 1) {
                                            $pevt = @{ progress = "$($ci+1)/$nChunks" } | ConvertTo-Json -Compress
                                            $writer.Write("data: $pevt`n`n")
                                        }
                                    }

                                    $tmpFile = [IO.Path]::GetTempFileName()
                                    [IO.File]::WriteAllText($tmpFile, $prompt, [System.Text.UTF8Encoding]::new($false))

                                    $psi = [Diagnostics.ProcessStartInfo]::new()
                                    $psi.FileName = $exe
                                    $psi.UseShellExecute = $false
                                    $psi.RedirectStandardOutput = $true
                                    $psi.RedirectStandardError = $true
                                    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
                                    $psi.Arguments = "-m `"$($script:currentConfig.modelPath)`" -c $ctxSize -ngl $ngl --no-display-prompt --no-warmup -n $nPredict --temp 0 --file `"$tmpFile`""

                                    $proc = [Diagnostics.Process]::new()
                                    $proc.StartInfo = $psi
                                    $proc.Start() | Out-Null

                                    $buf = New-Object char[] 64
                                    $rolling = ''
                                    while (-not $proc.HasExited -or -not $proc.StandardOutput.EndOfStream) {
                                        $read = $proc.StandardOutput.Read($buf, 0, 64)
                                        if ($read -gt 0) {
                                            $chk = -join $buf[0..($read - 1)]
                                            $rolling += $chk
                                            $rolling = & $cleanToken $rolling
                                            if ($rolling.Length -gt 5) {
                                                $toSend = $rolling.Substring(0, $rolling.Length - 5)
                                                $rolling = $rolling.Substring($rolling.Length - 5)
                                                $tevt = @{ token = $toSend } | ConvertTo-Json -Compress
                                                $writer.Write("data: $tevt`n`n")
                                            }
                                        } else {
                                            Start-Sleep -Milliseconds 15
                                        }
                                    }
                                    $null = $proc.WaitForExit(30000)
                                    if ($rolling) {
                                        $rolling = & $cleanToken $rolling
                                        if ($rolling.Trim()) {
                                            $tevt = @{ token = $rolling } | ConvertTo-Json -Compress
                                            $writer.Write("data: $tevt`n`n")
                                        }
                                    }
                                    if (Test-Path $tmpFile) { Remove-Item $tmpFile -Force }
                                    Log "  chunk $($ci+1)/$nChunks traduit" DarkGray
                                }

                                $sw.Stop()
                                $doneEvt = @{ done = $true; elapsed_s = $sw.Elapsed.TotalSeconds } | ConvertTo-Json -Compress
                                $writer.Write("data: $doneEvt`n`n")
                                $writer.Write("data: [DONE]`n`n")
                                $writer.Close()
                                Log "Traduit en $([Math]::Round($sw.Elapsed.TotalSeconds, 1))s ($nChunks chunks, stream)" Green
                                continue
                            } else {
                                $results = @()
                                for ($ci = 0; $ci -lt $nChunks; $ci++) {
                                    $chunkText = $chunks[$ci].Trim()
                                    $nPredict = [Math]::Max(128, [Math]::Min(1024, $chunkText.Length * 2))
                                    $prompt = "<2$target> $chunkText"

                                    $tmpFile = [IO.Path]::GetTempFileName()
                                    [IO.File]::WriteAllText($tmpFile, $prompt, [System.Text.UTF8Encoding]::new($false))

                                    $psi = [Diagnostics.ProcessStartInfo]::new()
                                    $psi.FileName = $exe
                                    $psi.UseShellExecute = $false
                                    $psi.RedirectStandardOutput = $true
                                    $psi.RedirectStandardError = $true
                                    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
                                    $psi.Arguments = "-m `"$($script:currentConfig.modelPath)`" -c $ctxSize -ngl $ngl --no-display-prompt --no-warmup -n $nPredict --temp 0 --file `"$tmpFile`""

                                    $proc = [Diagnostics.Process]::new()
                                    $proc.StartInfo = $psi
                                    $proc.Start() | Out-Null
                                    $stdout = $proc.StandardOutput.ReadToEnd()
                                    $null = $proc.WaitForExit(60000)
                                    if (Test-Path $tmpFile) { Remove-Item $tmpFile -Force }
                                    $chunkResult = & $cleanToken $stdout
                                    $chunkResult = $chunkResult.Trim()
                                    if ($proc.ExitCode -ne 0 -and -not $chunkResult) {
                                        $stderr = $proc.StandardError.ReadToEnd()
                                        throw "Erreur traduction chunk $($ci+1) (code $($proc.ExitCode)) : $($stderr.Trim().Split([char]10)[0])"
                                    }
                                    $results += $chunkResult
                                    Log "  chunk $($ci+1)/$nChunks traduit" DarkGray
                                }
                                $translation = $results -join "`n`n"
                            }
                        } else {
                            # Modele generaliste (Gemma, Bonsai, KAT-Coder) : traduction via /v1/chat/completions
                            $targetPort = if ($script:currentConfig -and $script:currentConfig.port) { $script:currentConfig.port } else { 8080 }
                            $procRunning = $script:currentProc -and -not $script:currentProc.HasExited
                            if (-not $procRunning) {
                                $conn = Get-NetTCPConnection -LocalPort $targetPort -State Listen -ErrorAction SilentlyContinue
                                if (-not $conn) {
                                    throw "Le serveur llama n'est pas en cours d'execution sur le port $targetPort"
                                }
                            }
                            $key = [Environment]::GetEnvironmentVariable('BONSAI_API_KEY', 'User')
                            if (-not $key) { $key = $env:BONSAI_API_KEY }
                            $headers = @{ 'Content-Type' = 'application/json; charset=utf-8' }
                            if ($key) { $headers['Authorization'] = "Bearer $key" }
                            $langMap = @{
                                'fr' = 'francais'; 'en' = 'anglais'; 'de' = 'allemand'; 'es' = 'espagnol';
                                'it' = 'italien';  'pt' = 'portugais'; 'nl' = 'neerlandais'; 'pl' = 'polonais';
                                'ru' = 'russe';    'zh' = 'chinois';   'ja' = 'japonais';    'ko' = 'coreen';
                                'ar' = 'arabe';    'tr' = 'turc'
                            }
                            $langName = if ($langMap.ContainsKey($target)) { $langMap[$target] } else { $target }
                            $systemPrompt = "Tu es un traducteur professionnel. Traduis fidelement le texte en $langName. Conserve scrupuleusement la structure, les listes a puces, les emojis et les sauts de ligne. Renvoie UNIQUEMENT la traduction, sans aucun commentaire ni introduction."

                            if ($isStream) {
                                $res.ContentType = 'text/event-stream; charset=utf-8'
                                $res.SendChunked = $true
                                $res.Headers['Cache-Control'] = 'no-cache'
                                $writer = [IO.StreamWriter]::new($res.OutputStream, [Text.Encoding]::UTF8)
                                $writer.AutoFlush = $true
                                
                                $chatPayload = @{
                                    messages = @(
                                        @{ role = 'system'; content = $systemPrompt },
                                        @{ role = 'user';   content = $input.text }
                                    )
                                    temperature = 0.2
                                    max_tokens  = 4096
                                    stream      = $true
                                } | ConvertTo-Json -Depth 4 -Compress
                                
                                $httpReq = [System.Net.HttpWebRequest]::Create("http://127.0.0.1:${targetPort}/v1/chat/completions")
                                $httpReq.Method = "POST"
                                $httpReq.ContentType = "application/json; charset=utf-8"
                                if ($key) { $httpReq.Headers["Authorization"] = "Bearer $key" }
                                $reqBytes = [Text.Encoding]::UTF8.GetBytes($chatPayload)
                                $httpReq.ContentLength = $reqBytes.Length
                                $reqStream = $httpReq.GetRequestStream()
                                $reqStream.Write($reqBytes, 0, $reqBytes.Length)
                                $reqStream.Close()
                                
                                $httpResp = $httpReq.GetResponse()
                                $reader = [IO.StreamReader]::new($httpResp.GetResponseStream(), [Text.Encoding]::UTF8)
                                while (-not $reader.EndOfStream) {
                                    $line = $reader.ReadLine()
                                    if ($line.StartsWith("data: ")) {
                                        $raw = $line.Substring(6).Trim()
                                        if ($raw -eq "[DONE]") { break }
                                        try {
                                            $j = $raw | ConvertFrom-Json
                                            if ($j.choices -and $j.choices[0].delta -and $j.choices[0].delta.content) {
                                                $token = $j.choices[0].delta.content
                                                $evt = @{ token = $token } | ConvertTo-Json -Compress
                                                $writer.Write("data: $evt`n`n")
                                            }
                                        } catch {}
                                    }
                                }
                                $reader.Close()
                                $httpResp.Close()
                                $sw.Stop()
                                $doneEvt = @{ done = $true; elapsed_s = $sw.Elapsed.TotalSeconds } | ConvertTo-Json -Compress
                                $writer.Write("data: $doneEvt`n`n")
                                $writer.Write("data: [DONE]`n`n")
                                $writer.Close()
                                Log "Traduit via LLM en $([Math]::Round($sw.Elapsed.TotalSeconds, 1))s (stream)" Green
                                continue
                            } else {
                                $chatPayload = @{
                                    messages = @(
                                        @{ role = 'system'; content = $systemPrompt },
                                        @{ role = 'user';   content = $input.text }
                                    )
                                    temperature = 0.2
                                    max_tokens  = 4096
                                    stream      = $false
                                } | ConvertTo-Json -Depth 4 -Compress
                                $payloadBytes = [Text.Encoding]::UTF8.GetBytes($chatPayload)
                                $resp = Invoke-RestMethod -Uri "http://127.0.0.1:${targetPort}/v1/chat/completions" `
                                    -Method POST -Headers $headers -Body $payloadBytes -TimeoutSec 90
                                if ($resp.choices -and $resp.choices.Count -gt 0) {
                                    $translation = $resp.choices[0].message.content.Trim()
                                }
                            }
                        }

                        $sw.Stop()
                        Log "Traduit en $([Math]::Round($sw.Elapsed.TotalSeconds, 1))s" Green
                        $body = @{
                            ok          = $true
                            translation = $translation
                            elapsed_s   = $sw.Elapsed.TotalSeconds
                        } | ConvertTo-Json -Depth 3 -Compress
                    } catch {
                        $res.StatusCode = 500
                        $body = @{ ok = $false; error = $_.Exception.Message } | ConvertTo-Json -Depth 2
                        Log "Erreur traduction: $($_.Exception.Message)" Red
                    }
                }
            }
        }
        elseif ($path -eq '/status' -and $req.HttpMethod -eq 'GET') {
            # Mode translate : pas de process persistant, mais le modele est quand meme actif
            $cfgMode = if ($script:currentConfig -and $script:currentConfig.PSObject.Properties['mode']) { $script:currentConfig.mode } else { 'chat' }
            $isTranslate = $cfgMode -eq 'translate'
            $running = if ($isTranslate) { [bool]$script:currentModel } else { $script:currentProc -and -not $script:currentProc.HasExited }
            $body = @{
                current = $script:currentModel
                runtime = $script:currentRuntime
                mode    = $cfgMode
                running = $running
                pid     = if ($script:currentProc -and -not $script:currentProc.HasExited) { $script:currentProc.Id } else { $null }
            } | ConvertTo-Json -Depth 3
        }
        elseif ($path -eq '/' -or $path -eq '/index.html') {
            $uiFile = Join-Path $root 'ui\index.html'
            if (Test-Path $uiFile) {
                $res.ContentType = 'text/html; charset=utf-8'
                $bytes = [IO.File]::ReadAllBytes($uiFile)
                $res.ContentLength64 = $bytes.Length
                $res.OutputStream.Write($bytes, 0, $bytes.Length)
                $res.OutputStream.Close()
                Log "$($req.HttpMethod) $path -> 200 (html)" Gray
                continue
            }
            $res.StatusCode = 404
            $body = '{"error":"ui/index.html introuvable"}'
        }
        else {
            $res.StatusCode = 404
            $body = '{"error":"endpoint inconnu"}'
        }

        $bytes = [Text.Encoding]::UTF8.GetBytes($body)
        $res.ContentLength64 = $bytes.Length
        $res.OutputStream.Write($bytes, 0, $bytes.Length)
        $res.OutputStream.Close()

        Log "$($req.HttpMethod) $path -> $($res.StatusCode)" Gray
    }
} finally {
    Stop-LogTail
    $listener.Stop()
    if ($script:currentProc -and -not $script:currentProc.HasExited) {
        Stop-BonsaiServer -Process $script:currentProc
    }
}
