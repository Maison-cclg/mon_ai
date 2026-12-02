Import-Module "$PSScriptRoot\..\scripts\lib\Bonsai.psm1" -Force

function New-TestConfig {
    param([string]$ModelPath)
    [pscustomobject]@{
        modelPath = $ModelPath; backend = 'hip'; ctxSize = 32768; port = 8080
        alias = 'bonsai'; reasoningEffort = 'medium'
        sampling = [pscustomobject]@{ temp = 1.0; topP = 0.95; topK = 20; minP = 0.05 }
        devices = [pscustomobject]@{ cpu = ''; vulkan = ''; hip = '' }
        fork = [pscustomobject]@{ url = 'u'; tag = 't' }
    }
}

Describe 'Get-BonsaiConfig' {
    It 'charge la config du projet' {
        $c = Get-BonsaiConfig
        $c.port | Should Be 8080
        $c.fork.tag | Should Be 'prism-b10770-6684606'
    }
    It 'refuse un fichier absent' {
        { Get-BonsaiConfig -Path 'TestDrive:\absent.json' } | Should Throw 'Config introuvable'
    }
    It 'refuse une cle manquante' {
        $p = Join-Path $TestDrive 'c.json'
        '{"modelPath":"x"}' | Set-Content $p
        { Get-BonsaiConfig -Path $p } | Should Throw 'Cle manquante'
    }
    It 'refuse un modele absent' {
        $p = Join-Path $TestDrive 'd.json'
        (New-TestConfig -ModelPath 'C:\nulle\part.gguf') | ConvertTo-Json -Depth 5 | Set-Content $p
        { Get-BonsaiConfig -Path $p } | Should Throw 'Modele introuvable'
    }
    It 'refuse un projecteur de vision absent' {
        $m = Join-Path $TestDrive 'm.gguf'
        'x' | Set-Content $m
        $c = New-TestConfig -ModelPath $m
        $c | Add-Member -NotePropertyName mmprojPath -NotePropertyValue 'C:\nulle\part-mmproj.gguf'
        $p = Join-Path $TestDrive 'e.json'
        $c | ConvertTo-Json -Depth 5 | Set-Content $p
        { Get-BonsaiConfig -Path $p } | Should Throw 'Projecteur de vision introuvable'
    }
}

Describe 'Get-ServerArgs' {
    $cfg = New-TestConfig -ModelPath 'C:\m\x.gguf'
    It 'place toutes les couches sur le GPU pour une variante GPU' {
        $a = (Get-ServerArgs -Config $cfg -Backend hip) -join ' '
        $a | Should Match '-ngl 99'
    }
    It 'ne place aucune couche sur le GPU en cpu' {
        $a = (Get-ServerArgs -Config $cfg -Backend cpu) -join ' '
        $a | Should Match '-ngl 0'
    }
    It 'ecoute sur le reseau seulement si on le demande' {
        ((Get-ServerArgs -Config $cfg -Backend hip -ListenHost '0.0.0.0') -join ' ') | Should Match '--host 0\.0\.0\.0 --port 8080'
    }
    It 'ecoute en local uniquement avec jinja et un seul slot' {
        $a = (Get-ServerArgs -Config $cfg -Backend hip) -join ' '
        $a | Should Match '--host 127\.0\.0\.1 --port 8080'
        $a | Should Match '--jinja'
        $a | Should Match '-np 1'
    }
    It 'journalise assez pour voir le placement des couches' {
        ((Get-ServerArgs -Config $cfg -Backend hip) -join ' ') | Should Match '-lv 4'
    }
    It 'refuse les requetes venant d un site web externe' {
        ((Get-ServerArgs -Config $cfg -Backend hip) -join ' ') | Should Match '--cors-origins localhost'
    }
    It 'garde le point decimal quelle que soit la culture' {
        $old = [Threading.Thread]::CurrentThread.CurrentCulture
        [Threading.Thread]::CurrentThread.CurrentCulture = 'fr-FR'
        try { $a = (Get-ServerArgs -Config $cfg -Backend hip) -join ' ' }
        finally { [Threading.Thread]::CurrentThread.CurrentCulture = $old }
        $a | Should Match '--top-p 0\.95'
        $a | Should Match '--min-p 0\.05'
    }
    It 'passe l effort de reflexion seulement s il est renseigne' {
        ((Get-ServerArgs -Config $cfg -Backend hip) -join ' ') | Should Match '--reasoning-effort medium'
        $cfg.reasoningEffort = ''
        ((Get-ServerArgs -Config $cfg -Backend hip) -join ' ') | Should Not Match '--reasoning-effort'
        $cfg.reasoningEffort = 'medium'
    }
    It 'utilise le contexte de la config par defaut et celui demande sinon' {
        ((Get-ServerArgs -Config $cfg -Backend hip) -join ' ') | Should Match '-c 32768'
        ((Get-ServerArgs -Config $cfg -Backend hip -CtxSize 65536) -join ' ') | Should Match '-c 65536'
    }
    It 'ajoute --device seulement si la config en nomme un' {
        ((Get-ServerArgs -Config $cfg -Backend vulkan) -join ' ') | Should Not Match '--device'
        $cfg.devices.vulkan = 'Vulkan0'
        ((Get-ServerArgs -Config $cfg -Backend vulkan) -join ' ') | Should Match '--device Vulkan0'
    }
    It 'met le chemin du modele entre guillemets' {
        (Get-ServerArgs -Config $cfg -Backend hip)[1] | Should Be '"C:\m\x.gguf"'
    }
}

Describe 'Get-ProfileArgs' {
    $cfg = New-TestConfig -ModelPath 'C:\m\x.gguf'
    It 'mesure toutes les profondeurs de contexte en une seule commande' {
        $a = (Get-ProfileArgs -Config $cfg -Backend hip) -join ' '
        $a | Should Match '-d 0,4096,16384,49152'
        $a | Should Match '-ngl 99'
        $a | Should Match '-o csv'
        $a | Should Match '--progress'
    }
    It 'applique le meme type de cache a K et V' {
        $a = (Get-ProfileArgs -Config $cfg -Backend hip -CacheType q8_0) -join ' '
        $a | Should Match '-ctk q8_0 -ctv q8_0'
    }
    It 'refuse une valeur de flash attention inconnue' {
        { Get-ProfileArgs -Config $cfg -Backend hip -FlashAttn 'oui' } | Should Throw
    }
    It 'garde la taille de lot par defaut si on ne la demande pas' {
        ((Get-ProfileArgs -Config $cfg -Backend hip) -join ' ') | Should Not Match '-ub'
    }
    It 'mesure plusieurs tailles de lot avec un -b qui les contient' {
        $a = (Get-ProfileArgs -Config $cfg -Backend hip -PromptTokens 4096 -UBatch 512, 1024, 4096) -join ' '
        $a | Should Match '-p 4096 '
        $a | Should Match '-ub 512,1024,4096 -b 4096'
    }
    It 'ajoute -dev seulement si la config en nomme un' {
        ((Get-ProfileArgs -Config $cfg -Backend hip) -join ' ') | Should Not Match '-dev'
        $cfg.devices.hip = 'ROCm0'
        ((Get-ProfileArgs -Config $cfg -Backend hip) -join ' ') | Should Match '-dev ROCm0'
        $cfg.devices.hip = ''
    }
}

Describe 'Get-OffloadInfo' {
    It 'lit un placement complet' {
        $r = Get-OffloadInfo -LogText "load_tensors: offloaded 65/65 layers to GPU`n"
        $r.Offloaded | Should Be 65
        $r.Total | Should Be 65
    }
    It 'lit un placement partiel' {
        $r = Get-OffloadInfo -LogText 'load_tensors: offloaded 10/65 layers to GPU'
        $r.Offloaded | Should Be 10
    }
    It 'renvoie null si la ligne est absente' {
        (Get-OffloadInfo -LogText 'rien ici') | Should Be $null
    }
}

Describe 'Test-PortFree' {
    It 'voit un port occupe' {
        $l = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::Loopback, 0)
        $l.Start()
        try { Test-PortFree -Port $l.LocalEndpoint.Port | Should Be $false }
        finally { $l.Stop() }
    }
    It 'voit un port libre' {
        $l = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::Loopback, 0)
        $l.Start(); $p = $l.LocalEndpoint.Port; $l.Stop()
        Test-PortFree -Port $p | Should Be $true
    }
}

Describe 'Select-BestRow' {
    function Row($b, $ctx, $gen, $free, $spill, $off = 65) {
        [pscustomobject]@{ backend = $b; ctx = $ctx; loaded = 'True'; layers_offloaded = $off
            layers_total = 65; gen_tps = "$gen"; vram_free_mb = "$free"; spill = "$spill" }
    }
    It 'prend la variante GPU la plus rapide puis son plus grand contexte valide' {
        $rows = @(
            (Row 'cpu' 32768 99 9000 'False' 0),
            (Row 'vulkan' 32768 12 6000 'False'),
            (Row 'hip' 32768 20 6000 'False'),
            (Row 'hip' 65536 19 2000 'False'),
            (Row 'hip' 131072 18 300 'False')
        )
        $r = Select-BestRow -Rows $rows
        $r.backend | Should Be 'hip'
        $r.ctx | Should Be 65536
    }
    It 'ecarte le cpu meme s il est le plus rapide' {
        $r = Select-BestRow -Rows @((Row 'cpu' 32768 99 9000 'False' 0), (Row 'vulkan' 32768 5 6000 'False'))
        $r.backend | Should Be 'vulkan'
    }
    It 'ecarte les lignes en debordement et les placements partiels' {
        $rows = @((Row 'hip' 32768 30 6000 'True'), (Row 'vulkan' 32768 25 6000 'False' 40))
        (Select-BestRow -Rows $rows) | Should Be $null
    }
}

Describe 'Start-BonsaiServer' {
    $model = Join-Path $TestDrive 'm.gguf'
    'x' | Set-Content $model
    $cfg = New-TestConfig -ModelPath $model
    It 'refuse de demarrer si le binaire de la variante est absent' {
        Mock -ModuleName Bonsai Get-BackendExe { 'C:\nulle\part\llama-server.exe' }
        { Start-BonsaiServer -Config $cfg -Backend cpu -LogDir $TestDrive } | Should Throw 'Binaire absent'
    }
    It 'refuse de demarrer si le port est pris' {
        Mock -ModuleName Bonsai Get-BackendExe { "$env:WINDIR\System32\cmd.exe" }
        $l = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::Loopback, 0)
        $l.Start()
        $cfg.port = $l.LocalEndpoint.Port
        try { { Start-BonsaiServer -Config $cfg -Backend cpu -LogDir $TestDrive } | Should Throw 'deja utilise' }
        finally { $l.Stop() }
    }
}

Describe 'Wait-ServerReady' {
    It 'rend la main des que le processus meurt' {
        $p = Start-Process cmd -ArgumentList '/c exit 1' -PassThru -WindowStyle Hidden
        $sw = [Diagnostics.Stopwatch]::StartNew()
        Wait-ServerReady -Process $p -Port 1 -TimeoutSec 60 | Should Be $false
        $sw.Elapsed.TotalSeconds -lt 10 | Should Be $true
    }
    It 'abandonne au bout du delai si rien ne repond' {
        $p = Start-Process cmd -ArgumentList '/c ping -n 30 127.0.0.1 > nul' -PassThru -WindowStyle Hidden
        try { Wait-ServerReady -Process $p -Port 1 -TimeoutSec 3 | Should Be $false }
        finally { Stop-BonsaiServer -Process $p }
        $p.HasExited | Should Be $true
    }
}

Describe 'opencode.json' {
    $root = Get-BonsaiRoot
    $cfg = Get-BonsaiConfig
    $oc = Get-Content (Join-Path $root 'opencode.json') -Raw | ConvertFrom-Json
    $prov = $oc.provider.local
    It 'pointe sur le serveur local au bon port' {
        $prov.options.baseURL | Should Be "http://127.0.0.1:$($cfg.port)/v1"
    }
    It 'declare le meme contexte que le serveur' {
        $prov.models.'modele-local'.limit.context | Should Be $cfg.ctxSize
    }
    It 'selectionne le modele local par defaut, sous un nom qui ne designe ni Bonsai ni Gemma' {
        $oc.model | Should Be 'local/modele-local'
        $prov.models.'modele-local'.name | Should Not Match '^(Ternary|Bonsai|Gemma)'
    }
    It 'envoie la cle d API de BONSAI_API_KEY (serve.ps1 -Lan)' {
        $prov.options.apiKey | Should Be '{env:BONSAI_API_KEY}'
    }
    It 'ne genere pas de titre (requete en parallele qui ralentit la reponse)' {
        $oc.agent.title.disable | Should Be $true
    }
}

Describe 'Get-ServerEnv' {
    $cfg = New-TestConfig -ModelPath 'C:\m\x.gguf'
    It 'laisse le noyau WMMA 256 desactive si la config ne le demande pas' {
        (Get-ServerEnv -Config $cfg -Backend hip).GGML_HIP_FATTN_WMMA_D256 | Should Be '0'
    }
    It 'active le noyau WMMA 256 sur hip quand la config le demande' {
        $cfg | Add-Member -NotePropertyName hipWmmaD256 -NotePropertyValue $true -Force
        (Get-ServerEnv -Config $cfg -Backend hip).GGML_HIP_FATTN_WMMA_D256 | Should Be '1'
    }
    It 'ne pose aucune variable pour les autres variantes' {
        $cfg | Add-Member -NotePropertyName hipWmmaD256 -NotePropertyValue $true -Force
        (Get-ServerEnv -Config $cfg -Backend vulkan).Count | Should Be 0
        (Get-ServerEnv -Config $cfg -Backend cpu).Count | Should Be 0
    }
}

Describe 'config du projet' {
    It 'active le noyau WMMA 256 pour le serveur hip' {
        (Get-ServerEnv -Config (Get-BonsaiConfig) -Backend hip).GGML_HIP_FATTN_WMMA_D256 | Should Be '1'
    }
}

Describe 'Get-ServerArgs : plafond de reflexion' {
    $cfg = New-TestConfig -ModelPath 'C:\m\x.gguf'
    It 'ne plafonne pas la reflexion si la config ne le demande pas' {
        ((Get-ServerArgs -Config $cfg -Backend hip) -join ' ') | Should Not Match '--reasoning-budget'
    }
    It 'passe le plafond de la config au serveur' {
        $cfg | Add-Member -NotePropertyName reasoningBudget -NotePropertyValue 6144 -Force
        ((Get-ServerArgs -Config $cfg -Backend hip) -join ' ') | Should Match '--reasoning-budget 6144'
    }
}

Describe 'Get-ServerArgs : interface de test' {
    $cfg = New-TestConfig -ModelPath 'C:\m\x.gguf'
    It 'ne charge pas de projecteur de vision si la config n en nomme pas' {
        ((Get-ServerArgs -Config $cfg -Backend hip) -join ' ') | Should Not Match '--mmproj'
    }
    It 'garde l interface integree si la config ne nomme pas de dossier' {
        ((Get-ServerArgs -Config $cfg -Backend hip) -join ' ') | Should Not Match '--path'
    }
    It 'sert le dossier ui du projet quand la config le demande' {
        $cfg | Add-Member -NotePropertyName uiPath -NotePropertyValue 'ui' -Force
        ((Get-ServerArgs -Config $cfg -Backend hip) -join ' ') | Should Match '--path ".*\\ui"'
    }
    It 'trouve la page dans le dossier ui du projet' {
        Test-Path (Join-Path (Get-BonsaiRoot) 'ui\index.html') | Should Be $true
    }
}

Describe 'Get-ServerArgs : slots' {
    $cfg = New-TestConfig -ModelPath 'C:\m\x.gguf'
    It 'garde un seul slot sans cache commun si la config ne dit rien' {
        $a = (Get-ServerArgs -Config $cfg -Backend hip) -join ' '
        $a | Should Match '-np 1 '
        $a | Should Not Match '--kv-unified'
    }
    It 'ouvre plusieurs slots sur un cache commun quand la config le demande' {
        $cfg | Add-Member -NotePropertyName slots -NotePropertyValue 2 -Force
        $a = (Get-ServerArgs -Config $cfg -Backend hip) -join ' '
        $a | Should Match '-np 2 '
        $a | Should Match '--kv-unified --no-cache-idle-slots'
        $cfg.PSObject.Properties.Remove('slots')
    }
    It 'ouvre deux slots dans la config du projet' {
        ((Get-ServerArgs -Config (Get-BonsaiConfig) -Backend hip) -join ' ') | Should Match '-np 2 '
    }
}

Describe 'Get-ServerArgs : decodage speculatif' {
    $cfg = New-TestConfig -ModelPath 'C:\m\x.gguf'
    It 'n ajoute pas --spec-type si la config ne le demande pas' {
        ((Get-ServerArgs -Config $cfg -Backend hip) -join ' ') | Should Not Match '--spec-type'
    }
    It 'ajoute --spec-type avec le mode de la config' {
        $cfg | Add-Member -NotePropertyName specType -NotePropertyValue 'ngram-mod' -Force
        ((Get-ServerArgs -Config $cfg -Backend hip) -join ' ') | Should Match '--spec-type ngram-mod'
    }
    It 'ajoute les reglages fins apres le mode' {
        $cfg | Add-Member -NotePropertyName specType -NotePropertyValue 'ngram-simple' -Force
        $cfg | Add-Member -NotePropertyName specArgs -NotePropertyValue @('--spec-ngram-simple-size-n', '6') -Force
        ((Get-ServerArgs -Config $cfg -Backend hip) -join ' ') | Should Match '--spec-type ngram-simple --spec-ngram-simple-size-n 6'
        $cfg.PSObject.Properties.Remove('specArgs')
    }
    It 'ignore un mode vide' {
        $cfg | Add-Member -NotePropertyName specType -NotePropertyValue '' -Force
        ((Get-ServerArgs -Config $cfg -Backend hip) -join ' ') | Should Not Match '--spec-type'
    }
    It 'est active dans la config du projet' {
        ((Get-ServerArgs -Config (Get-BonsaiConfig) -Backend hip) -join ' ') | Should Match '--spec-type draft-mtp --spec-draft-n-max 2'
    }
}

Describe 'config Gemma (serve.ps1 -Model gemma)' {
    $g = Get-Content (Join-Path (Get-BonsaiRoot) 'config\gemma.json') -Raw | ConvertFrom-Json
    $g | Add-Member -NotePropertyName modelPath -NotePropertyValue 'C:\m\gemma.gguf' -Force
    $a = (Get-ServerArgs -Config $g -Backend hip) -join ' '
    It 'prend le port de Bonsai (un seul serveur a la fois) et se presente sous son propre nom' {
        $g.port | Should Be (Get-BonsaiConfig).port
        $g.alias | Should Be 'gemma'
    }
    It 'plafonne la reflexion a 512 tokens (izio-core ne transmet pas le plafond du coach)' {
        $a | Should Match '--reasoning-budget 512 '
    }
    It 'charge le projecteur de vision (images dans les messages)' {
        $a | Should Match '--mmproj "\S+mmproj\S+\.gguf"'
    }
    It 'n envoie pas d effort de reflexion' {
        $a | Should Not Match '--reasoning-effort'
    }
    It 'decode avec la tete MTP de Gemma (brouillon de 3) et la recherche dans le texte deja ecrit' {
        $a | Should Match '--spec-type draft-mtp,ngram-mod -md \S+assistant-MTP\S+\.gguf --spec-draft-n-max 3'
    }
}

Describe 'config madlad-400 (traduction specialisee)' {
    $root = Get-BonsaiRoot
    $cfgPath = Join-Path $root 'config\madlad-400.json'
    $m = Get-Content $cfgPath -Raw | ConvertFrom-Json

    It 'est en mode translate' {
        $m.mode | Should Be 'translate'
    }
    It 'utilise une temperature nulle pour une traduction deterministe' {
        $m.sampling.temp | Should Be 0
    }
    It 'utilise le meme port que les autres modeles (un seul serveur a la fois)' {
        $m.port | Should Be (Get-BonsaiConfig).port
    }
    It 'accepte la validation sans fork ni reasoningEffort' {
        # Creer un fichier de config minimal de traduction pointant sur un fichier factice
        $p = Join-Path $TestDrive 'madlad-test.json'
        $fakePath = Join-Path $TestDrive 'model.gguf'
        'x' | Set-Content $fakePath
        @{
            runtime  = 'llama'
            mode     = 'translate'
            modelPath = $fakePath
            backend  = 'vulkan'
            ctxSize  = 1024
            port     = 8080
            alias    = 'madlad-test'
        } | ConvertTo-Json | Set-Content $p
        { Get-BonsaiConfig -Path $p } | Should Not Throw
    }
    It 'rejette une config translate sans alias' {
        $p = Join-Path $TestDrive 'madlad-bad.json'
        $fakePath = Join-Path $TestDrive 'model.gguf'
        'x' | Set-Content $fakePath
        @{
            runtime   = 'llama'
            mode      = 'translate'
            modelPath = $fakePath
            backend   = 'vulkan'
            ctxSize   = 1024
            port      = 8080
        } | ConvertTo-Json | Set-Content $p
        { Get-BonsaiConfig -Path $p } | Should Throw 'Cle manquante'
    }
    It 'est en backend vulkan' {
        $m.backend | Should Be 'vulkan'
    }
}
