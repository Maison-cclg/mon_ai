# Bonsai en local comme assistant de code — plan d'implémentation

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Faire tourner `Ternary-Bonsai-2-27B-PQ2_0.gguf` sur le GPU de la machine avec un moteur compilé localement, et le brancher sur OpenCode.

**Architecture:** Un clone figé du fork PrismML de llama.cpp est compilé en trois variantes (`cpu`, `hip`, `vulkan`). Un module PowerShell commun démarre `llama-server`, vérifie la justesse des réponses et mesure vitesse et mémoire par l'API HTTP. Quatre scripts minces (`build`, `check`, `bench`, `serve`) s'appuient sur ce module et sur un fichier de configuration unique.

**Tech Stack:** PowerShell 5.1, Pester 3.4.0 (déjà installé), CMake 3.31 + Ninja + MSVC 14.44 de Visual Studio 2022, clang du SDK AMD ROCm 6.4, SDK Vulkan (à installer), OpenCode 1.18.31.

**Spec:** `docs/superpowers/specs/2026-10-10-bonsai-local-design.md`

## Global Constraints

- Fork : `https://github.com/PrismML-Eng/llama.cpp`, tag `prism-b10770-6684606`, cloné dans `vendor/llama.cpp/`.
- Modèle : `C:\models_ai\Ternary-Bonsai-2-27B-PQ2_0.gguf`, jamais copié ni modifié.
- Le serveur écoute sur `127.0.0.1:8080` uniquement.
- Variantes GPU : toutes les couches sur la carte (`-ngl 99`). La variante `cpu` n'est qu'une référence.
- Cible ROCm de la RX 9060 XT : `gfx1200` (présente dans `C:\Program Files\AMD\ROCm\6.4\bin\rocblas\library`).
- Échantillonnage : température 1,0, top-p 0,95, top-k 20, min-p 0,05 ; `--reasoning-effort medium`.
- Contexte initial 32 768 ; contexte retenu = le plus grand qui laisse au moins 1 024 Mo de VRAM libre sans débordement en mémoire partagée.
- Seuil de confort : 15 tokens par seconde en génération.
- Scripts en PowerShell 5.1, **en ASCII pur** (pas d'accents : PS 5.1 lit les fichiers sans BOM en ANSI). Nombres convertis en texte par interpolation (`"$x"`), jamais par `-f`, pour garder le point décimal sur un Windows français.
- Syntaxe Pester 3.4 : `Should Be`, `Should Match`, `Should Throw` (sans tiret).
- `vendor/` et `build/` restent hors du dépôt git.
- **Accord de l'utilisateur requis au moment de l'exécution** pour : le `git clone` du fork (tâche 2) et l'installation du SDK Vulkan (tâche 5). L'installation du SDK Vulkan est faite par l'utilisateur lui-même.
- Messages de commit terminés par `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.

## Review Focus

Cas que la spec implique sans les détailler, du plus probable au moins probable. Chacun a son test dans la tâche indiquée.

1. **Port 8080 déjà pris** (LM Studio et Ollama sont installés) : le démarrage doit échouer tout de suite avec un message clair, pas attendre dix minutes. Test dans la tâche 1 (`Test-PortFree`) et la tâche 3 (`Start-BonsaiServer`).
2. **Variante GPU qui retombe en silence sur le processeur** ou ne place qu'une partie des couches : doit être détectée et refusée. Test dans la tâche 1 (`Get-OffloadInfo`).
3. **Débordement de la VRAM vers la mémoire partagée** quand le contexte est trop grand : la ligne de mesure doit être marquée et exclue du choix. Test dans la tâche 1 (`Select-BestRow`).
4. **Serveur qui meurt pendant le chargement** (contexte trop grand, DLL ROCm absente) : l'attente doit s'arrêter dès la mort du processus, et aucun `llama-server` orphelin ne doit rester. Test dans la tâche 3 (`Wait-ServerReady`).
5. **Tailles de contexte désynchronisées** entre `config/model.json` et `opencode.json` : OpenCode enverrait plus de tokens que le serveur n'en accepte. Test dans la tâche 7.

## Fichiers

| Fichier | Responsabilité |
|---|---|
| `config/model.json` | Source unique des réglages |
| `scripts/lib/Bonsai.psm1` | Fonctions communes : config, arguments, cycle de vie du serveur, mesures |
| `tests/Bonsai.Tests.ps1` | Tests Pester du module |
| `scripts/fetch.ps1` | Clone le fork au tag figé |
| `scripts/build.ps1` | Compile une variante |
| `scripts/check.ps1` | Vérifie la justesse d'une variante |
| `scripts/bench.ps1` | Mesure les variantes, écrit `bench/results.csv` |
| `scripts/serve.ps1` | Lance le serveur retenu au premier plan |
| `opencode.json` | Fournisseur local pour OpenCode |

---

### Task 1: Configuration et fonctions pures du module

**Files:**
- Create: `config/model.json`
- Create: `scripts/lib/Bonsai.psm1`
- Test: `tests/Bonsai.Tests.ps1`

**Interfaces:**
- Produces:
  - `Get-BonsaiRoot` → `[string]` racine du projet
  - `Get-BonsaiConfig [-Path <string>]` → objet config ; lève une exception si fichier, clé ou modèle manquant
  - `Get-ServerArgs -Config <obj> -Backend <cpu|vulkan|hip> [-CtxSize <int>]` → `[string[]]`
  - `Get-BackendExe -Backend <string>` → `[string]` chemin de `llama-server.exe`
  - `Get-OffloadInfo -LogText <string>` → `@{Offloaded=<int>; Total=<int>}` ou `$null`
  - `Test-PortFree -Port <int>` → `[bool]`
  - `Select-BestRow -Rows <obj[]> [-MinFreeMB <int>]` → ligne retenue ou `$null`

- [ ] **Step 1: Écrire la configuration**

`config/model.json` :

```json
{
  "modelPath": "C:\\models_ai\\Ternary-Bonsai-2-27B-PQ2_0.gguf",
  "backend": "hip",
  "ctxSize": 32768,
  "port": 8080,
  "alias": "bonsai",
  "reasoningEffort": "medium",
  "sampling": { "temp": 1.0, "topP": 0.95, "topK": 20, "minP": 0.05 },
  "devices": { "cpu": "", "vulkan": "", "hip": "" },
  "fork": {
    "url": "https://github.com/PrismML-Eng/llama.cpp",
    "tag": "prism-b10770-6684606"
  }
}
```

`backend` vaut `hip` par défaut provisoire ; la tâche 5 le remplace par la variante mesurée la meilleure.

- [ ] **Step 2: Écrire les tests qui échouent**

`tests/Bonsai.Tests.ps1` :

```powershell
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
    It 'ecoute en local uniquement avec jinja et un seul slot' {
        $a = (Get-ServerArgs -Config $cfg -Backend hip) -join ' '
        $a | Should Match '--host 127\.0\.0\.1 --port 8080'
        $a | Should Match '--jinja'
        $a | Should Match '-np 1'
    }
    It 'garde le point decimal quelle que soit la culture' {
        $old = [Threading.Thread]::CurrentThread.CurrentCulture
        [Threading.Thread]::CurrentThread.CurrentCulture = 'fr-FR'
        try { $a = (Get-ServerArgs -Config $cfg -Backend hip) -join ' ' }
        finally { [Threading.Thread]::CurrentThread.CurrentCulture = $old }
        $a | Should Match '--top-p 0\.95'
        $a | Should Match '--min-p 0\.05'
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
```

- [ ] **Step 3: Lancer les tests et constater l'échec**

Run: `Invoke-Pester D:\boulot\ai_local\tests`
Expected: échec à l'import, `Bonsai.psm1` introuvable.

- [ ] **Step 4: Écrire le module**

`scripts/lib/Bonsai.psm1` :

```powershell
Set-StrictMode -Version 2.0

$script:Root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$script:GpuBackends = @('vulkan', 'hip')

function Get-BonsaiRoot { $script:Root }

function Get-BonsaiConfig {
    param([string]$Path = (Join-Path $script:Root 'config\model.json'))
    if (-not (Test-Path $Path)) { throw "Config introuvable : $Path" }
    $c = Get-Content $Path -Raw | ConvertFrom-Json
    foreach ($k in 'modelPath', 'backend', 'ctxSize', 'port', 'alias', 'reasoningEffort', 'sampling', 'devices', 'fork') {
        if ($null -eq $c.PSObject.Properties[$k]) { throw "Cle manquante dans la config : $k" }
    }
    if (-not (Test-Path $c.modelPath)) { throw "Modele introuvable : $($c.modelPath)" }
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
        [int]$CtxSize = 0
    )
    if ($CtxSize -le 0) { $CtxSize = [int]$Config.ctxSize }
    $ngl = 0
    if ($script:GpuBackends -contains $Backend) { $ngl = 99 }
    $s = $Config.sampling
    $a = @(
        '-m', ('"' + $Config.modelPath + '"'),
        '-c', $CtxSize, '-ngl', $ngl, '-np', 1,
        '--host', '127.0.0.1', '--port', $Config.port,
        '--jinja', '--alias', $Config.alias,
        '--reasoning-effort', $Config.reasoningEffort,
        '--temp', $s.temp, '--top-p', $s.topP, '--top-k', $s.topK, '--min-p', $s.minP
    )
    $dev = $Config.devices.$Backend
    if ($dev) { $a += @('--device', $dev) }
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

Export-ModuleMember -Function *-*
```

- [ ] **Step 5: Lancer les tests et constater la réussite**

Run: `Invoke-Pester D:\boulot\ai_local\tests`
Expected: `Passed: 19 Failed: 0`.

- [ ] **Step 6: Commit**

```powershell
git -C D:\boulot\ai_local add config scripts tests
git -C D:\boulot\ai_local commit -m "Add config and pure helpers for the Bonsai launcher"
```

---

### Task 2: Récupérer et compiler le fork (variante cpu)

**Files:**
- Create: `scripts/fetch.ps1`
- Create: `scripts/build.ps1`

**Interfaces:**
- Consumes: `Get-BonsaiConfig`, `Get-BonsaiRoot` (tâche 1).
- Produces: `build/<backend>/bin/llama-server.exe` ; `build.ps1 -Backend <cpu|vulkan|hip>` sort avec le code 0 en cas de succès, non nul sinon, journal dans `build/<backend>/build.log`.

- [ ] **Step 1: Écrire `scripts/fetch.ps1`**

```powershell
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot\lib\Bonsai.psm1" -Force
$cfg = Get-BonsaiConfig
$dest = Join-Path (Get-BonsaiRoot) 'vendor\llama.cpp'
if (Test-Path (Join-Path $dest '.git')) {
    $tag = git -C $dest describe --tags --exact-match 2>$null
    if ($tag -ne $cfg.fork.tag) { throw "vendor\llama.cpp est sur '$tag', attendu '$($cfg.fork.tag)'. Supprimer le dossier puis relancer." }
    Write-Host "Sources deja presentes au tag $tag"
    exit 0
}
git clone --depth 1 --branch $cfg.fork.tag $cfg.fork.url $dest
if ($LASTEXITCODE -ne 0) { throw 'git clone a echoue' }
Write-Host "Sources clonees au tag $($cfg.fork.tag)"
```

- [ ] **Step 2: Demander l'accord de l'utilisateur, puis cloner**

Demander : « Puis-je cloner `https://github.com/PrismML-Eng/llama.cpp` (tag `prism-b10770-6684606`, clone superficiel) dans `vendor/llama.cpp` ? ». Ne lancer la commande qu'après un oui.

Run: `powershell -File D:\boulot\ai_local\scripts\fetch.ps1`
Expected: `Sources clonees au tag prism-b10770-6684606`.

- [ ] **Step 3: Vérifier les options de compilation dans les sources clonées**

Run:
```powershell
Select-String -Path D:\boulot\ai_local\vendor\llama.cpp\ggml\CMakeLists.txt -Pattern 'GGML_HIP|GGML_VULKAN|GGML_NATIVE'
Select-String -Path D:\boulot\ai_local\vendor\llama.cpp\docs\build.md -Pattern 'GPU_TARGETS'
```
Expected: les options `GGML_HIP`, `GGML_VULKAN` et `GGML_NATIVE` existent et `build.md` cite `GPU_TARGETS`. Si un nom diffère, corriger `build.ps1` à l'étape suivante avec le nom lu ici.

- [ ] **Step 4: Écrire `scripts/build.ps1`**

```powershell
param([Parameter(Mandatory)][ValidateSet('cpu', 'vulkan', 'hip')][string]$Backend)
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot\lib\Bonsai.psm1" -Force

$root = Get-BonsaiRoot
$src = Join-Path $root 'vendor\llama.cpp'
$out = Join-Path $root "build\$Backend"
if (-not (Test-Path (Join-Path $src 'CMakeLists.txt'))) { throw 'Sources absentes : lancer scripts\fetch.ps1' }

$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$vs = & $vswhere -latest -products * -version '[17.0,18.0)' -property installationPath
if (-not $vs) { throw 'Visual Studio 2022 introuvable' }
$vcvars = Join-Path $vs 'VC\Auxiliary\Build\vcvars64.bat'
$cmakeDir = Join-Path $vs 'Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin'
$ninjaDir = Join-Path $vs 'Common7\IDE\CommonExtensions\Microsoft\CMake\Ninja'

$flags = @('-G Ninja', '-DCMAKE_BUILD_TYPE=Release', '-DLLAMA_BUILD_TESTS=OFF', '-DLLAMA_BUILD_EXAMPLES=OFF', '-DLLAMA_CURL=OFF')
$extraPath = ''
switch ($Backend) {
    'vulkan' {
        if (-not $env:VULKAN_SDK) { throw 'VULKAN_SDK non defini : installer le SDK Vulkan puis rouvrir le terminal' }
        $flags += '-DGGML_VULKAN=ON'
    }
    'hip' {
        if (-not $env:HIP_PATH) { throw 'HIP_PATH non defini : SDK ROCm absent' }
        $extraPath = (Join-Path $env:HIP_PATH 'bin') + ';'
        $flags += @('-DGGML_HIP=ON', '-DGPU_TARGETS=gfx1200', '-DCMAKE_C_COMPILER=clang', '-DCMAKE_CXX_COMPILER=clang++')
    }
}

New-Item -ItemType Directory -Force $out | Out-Null
$log = Join-Path $out 'build.log'
$cmd = Join-Path $out 'build.cmd'
@(
    '@echo off',
    "call `"$vcvars`" || exit /b 1",
    "set `"PATH=$extraPath$cmakeDir;$ninjaDir;%PATH%`"",
    "cmake -S `"$src`" -B `"$out`" $($flags -join ' ') || exit /b 1",
    "cmake --build `"$out`" --target llama-server llama-cli llama-bench || exit /b 1"
) | Set-Content -Encoding ASCII $cmd

cmd /c "`"$cmd`" > `"$log`" 2>&1"
if ($LASTEXITCODE -ne 0) {
    Get-Content $log -Tail 30
    Write-Host "ECHEC de la compilation $Backend, journal : $log"
    exit 1
}
$exe = Get-BackendExe -Backend $Backend
if (-not (Test-Path $exe)) { Write-Host "ECHEC : $exe absent apres compilation"; exit 1 }
Write-Host "OK : $exe"
```

- [ ] **Step 5: Vérifier le refus quand un prérequis manque**

Run: `powershell -Command "$env:VULKAN_SDK=''; & D:\boulot\ai_local\scripts\build.ps1 -Backend vulkan"`
Expected: erreur `VULKAN_SDK non defini`, aucun dossier `build\vulkan\bin` créé.

- [ ] **Step 6: Compiler la variante cpu**

Run: `powershell -File D:\boulot\ai_local\scripts\build.ps1 -Backend cpu` (prévoir 5 à 15 minutes)
Expected: `OK : D:\boulot\ai_local\build\cpu\bin\llama-server.exe`.

- [ ] **Step 7: Vérifier que le binaire démarre**

Run: `D:\boulot\ai_local\build\cpu\bin\llama-server.exe --version`
Expected: une ligne de version contenant `6684606`.

- [ ] **Step 8: Commit**

```powershell
git -C D:\boulot\ai_local add scripts/fetch.ps1 scripts/build.ps1
git -C D:\boulot\ai_local commit -m "Add fetch and build scripts for the PrismML llama.cpp fork"
```

---

### Task 3: Cycle de vie du serveur et vérification de justesse

**Files:**
- Modify: `scripts/lib/Bonsai.psm1` (ajout de fonctions avant `Export-ModuleMember`)
- Modify: `tests/Bonsai.Tests.ps1` (ajout en fin de fichier)
- Create: `scripts/check.ps1`

**Interfaces:**
- Consumes: `Get-ServerArgs`, `Get-BackendExe`, `Test-PortFree`, `Get-OffloadInfo` (tâche 1) ; `build/cpu/bin/llama-server.exe` (tâche 2).
- Produces:
  - `Start-BonsaiServer -Config <obj> -Backend <string> -LogDir <string> [-CtxSize <int>]` → `[Diagnostics.Process]` ; journal dans `<LogDir>\server.err.log`
  - `Wait-ServerReady -Process <Process> -Port <int> [-TimeoutSec <int>]` → `[bool]`
  - `Stop-BonsaiServer -Process <Process>`
  - `Invoke-BonsaiChat -Port <int> -Prompt <string> [-MaxTokens <int>] [-Temperature <double>] [-Seed <int>]` → réponse JSON de `/v1/chat/completions` (avec `.choices[0].message.content` et `.timings`)
  - `check.ps1 -Backend <string>` → code 0 si la variante est juste, 1 sinon

- [ ] **Step 1: Ajouter les tests qui échouent**

À la fin de `tests/Bonsai.Tests.ps1` :

```powershell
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
```

- [ ] **Step 2: Lancer les tests et constater l'échec**

Run: `Invoke-Pester D:\boulot\ai_local\tests`
Expected: les 4 nouveaux tests échouent (`Start-BonsaiServer` et `Wait-ServerReady` non reconnus), les 19 anciens passent.

- [ ] **Step 3: Ajouter les fonctions au module**

Dans `scripts/lib/Bonsai.psm1`, juste avant `Export-ModuleMember` :

```powershell
function Start-BonsaiServer {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$Backend,
        [Parameter(Mandatory)][string]$LogDir,
        [int]$CtxSize = 0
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
    $a = Get-ServerArgs -Config $Config -Backend $Backend -CtxSize $CtxSize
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
```

- [ ] **Step 4: Lancer les tests et constater la réussite**

Run: `Invoke-Pester D:\boulot\ai_local\tests`
Expected: `Passed: 23 Failed: 0`.

- [ ] **Step 5: Écrire `scripts/check.ps1`**

```powershell
param([Parameter(Mandatory)][ValidateSet('cpu', 'vulkan', 'hip')][string]$Backend)
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot\lib\Bonsai.psm1" -Force

$cases = @(
    @{ Prompt = 'Combien font 17 fois 23 ? Reponds uniquement par le nombre.'; Pattern = '\b391\b' },
    @{ Prompt = 'Quelle est la capitale de la France ? Reponds en un seul mot.'; Pattern = '\bParis\b' },
    @{ Prompt = 'Ecris en Python une fonction add(a, b) qui renvoie la somme. Donne uniquement le code.'; Pattern = 'def add\(a, b\):\s*\n\s+return a \+ b' }
)

$cfg = Get-BonsaiConfig
$logDir = Join-Path (Get-BonsaiRoot) "build\$Backend\logs"
$proc = Start-BonsaiServer -Config $cfg -Backend $Backend -CtxSize 8192 -LogDir $logDir
$fail = 0
try {
    if (-not (Wait-ServerReady -Process $proc -Port $cfg.port)) {
        Get-Content (Join-Path $logDir 'server.err.log') -Tail 20
        Write-Host "ECHEC $Backend : le serveur n'a pas demarre"
        exit 1
    }
    if ($Backend -ne 'cpu') {
        $off = Get-OffloadInfo -LogText (Get-Content (Join-Path $logDir 'server.err.log') -Raw)
        if ($null -eq $off) { Write-Host "ECHEC $Backend : placement GPU introuvable dans le journal"; exit 1 }
        if ($off.Offloaded -ne $off.Total) { Write-Host "ECHEC $Backend : $($off.Offloaded)/$($off.Total) couches sur le GPU"; exit 1 }
        Write-Host "Placement GPU : $($off.Offloaded)/$($off.Total) couches"
    }
    foreach ($c in $cases) {
        $r = Invoke-BonsaiChat -Port $cfg.port -Prompt $c.Prompt
        $text = "$($r.choices[0].message.content)"
        if ($text -match $c.Pattern) { Write-Host "OK    $($c.Prompt)" }
        else { $fail++; Write-Host "FAUX  $($c.Prompt)"; Write-Host "      recu : $text" }
    }
} finally {
    Stop-BonsaiServer -Process $proc
}
if ($fail -gt 0) { Write-Host "ECHEC $Backend : $fail reponse(s) fausse(s) sur $($cases.Count)"; exit 1 }
Write-Host "VALIDE $Backend"
```

- [ ] **Step 6: Valider la référence cpu**

Run: `powershell -File D:\boulot\ai_local\scripts\check.ps1 -Backend cpu` (plusieurs minutes : le modèle réfléchit avant de répondre)
Expected: trois lignes `OK`, puis `VALIDE cpu`.

Si le serveur démarre mais qu'une réponse est jugée fausse alors que le texte reçu est correct sous une autre forme, élargir le motif de ce cas dans `$cases` et relancer. Si le texte reçu est incohérent, arrêter : le moteur ne lit pas correctement le modèle, à signaler à l'utilisateur avant d'aller plus loin.

- [ ] **Step 7: Confirmer le format de la ligne de placement GPU**

Run: `Select-String -Path D:\boulot\ai_local\build\cpu\logs\server.err.log -Pattern 'offloaded'`
Expected: une ligne de la forme `offloaded 0/65 layers to GPU`. Si le fork écrit cette ligne autrement, adapter l'expression dans `Get-OffloadInfo` et les trois textes d'exemple du test `Get-OffloadInfo`, puis relancer `Invoke-Pester`.

- [ ] **Step 8: Vérifier qu'aucun serveur ne reste en mémoire**

Run: `Get-Process llama-server -ErrorAction SilentlyContinue`
Expected: aucune sortie.

- [ ] **Step 9: Commit**

```powershell
git -C D:\boulot\ai_local add scripts tests
git -C D:\boulot\ai_local commit -m "Add server lifecycle helpers and correctness check"
```

---

### Task 4: Variante GPU ROCm (hip)

**Files:**
- Modify: `config/model.json` (clé `devices.hip`, seulement si plusieurs cartes sont listées)

**Interfaces:**
- Consumes: `build.ps1`, `check.ps1` (tâches 2 et 3).
- Produces: `build/hip/bin/llama-server.exe` et un verdict `VALIDE hip` ou `ECHEC hip`.

- [ ] **Step 1: Compiler**

Run: `powershell -File D:\boulot\ai_local\scripts\build.ps1 -Backend hip` (prévoir 10 à 30 minutes)
Expected: `OK : D:\boulot\ai_local\build\hip\bin\llama-server.exe`.

En cas d'échec, lire la première erreur de `build\hip\build.log`. Ne pas modifier les sources du fork : c'est le périmètre du sous-projet 2. Noter l'erreur, passer à la tâche 5.

- [ ] **Step 2: Lister les cartes vues par le moteur**

Run:
```powershell
$env:PATH = "$env:HIP_PATH\bin;$env:PATH"
D:\boulot\ai_local\build\hip\bin\llama-server.exe --list-devices
```
Expected: la `AMD Radeon RX 9060 XT` apparaît. Si une seule carte est listée, laisser `devices.hip` vide. Si plusieurs le sont (carte intégrée du Ryzen), écrire le nom exact de la RX 9060 XT tel qu'affiché dans `devices.hip` de `config/model.json`.

- [ ] **Step 3: Vérifier la justesse sur le GPU**

Run: `powershell -File D:\boulot\ai_local\scripts\check.ps1 -Backend hip`
Expected: `Placement GPU : N/N couches`, trois `OK`, `VALIDE hip`.

Un `ECHEC` avec des réponses incohérentes est un résultat attendu possible (noyau ternaire absent du backend). Le consigner tel quel : il alimente le sous-projet 2.

- [ ] **Step 4: Commit si la config a changé**

```powershell
git -C D:\boulot\ai_local add config/model.json
git -C D:\boulot\ai_local commit -m "Pin the ROCm device for the Bonsai server"
```

---

### Task 5: Variante GPU Vulkan

**Files:**
- Modify: `config/model.json` (clé `devices.vulkan`, seulement si plusieurs cartes sont listées)

**Interfaces:**
- Consumes: `build.ps1`, `check.ps1`.
- Produces: `build/vulkan/bin/llama-server.exe` et un verdict `VALIDE vulkan` ou `ECHEC vulkan`.

- [ ] **Step 1: Faire installer le SDK Vulkan par l'utilisateur**

Demander à l'utilisateur d'installer lui-même le SDK Vulkan pour Windows depuis `https://vulkan.lunarg.com/sdk/home#windows` avec les réglages par défaut, puis de rouvrir la session pour que `VULKAN_SDK` soit défini. Ne pas télécharger ni lancer l'installeur à sa place.

- [ ] **Step 2: Vérifier le prérequis**

Run: `$env:VULKAN_SDK; & "$env:VULKAN_SDK\Bin\glslc.exe" --version`
Expected: un chemin puis une ligne de version `shaderc`.

- [ ] **Step 3: Compiler**

Run: `powershell -File D:\boulot\ai_local\scripts\build.ps1 -Backend vulkan`
Expected: `OK : D:\boulot\ai_local\build\vulkan\bin\llama-server.exe`.

- [ ] **Step 4: Lister les cartes et fixer la bonne si besoin**

Run: `D:\boulot\ai_local\build\vulkan\bin\llama-server.exe --list-devices`
Expected: la RX 9060 XT apparaît. Même règle qu'à la tâche 4 pour `devices.vulkan`.

- [ ] **Step 5: Vérifier la justesse sur le GPU**

Run: `powershell -File D:\boulot\ai_local\scripts\check.ps1 -Backend vulkan`
Expected: `VALIDE vulkan`, ou un `ECHEC` consigné tel quel.

- [ ] **Step 6: Commit si la config a changé**

```powershell
git -C D:\boulot\ai_local add config/model.json
git -C D:\boulot\ai_local commit -m "Pin the Vulkan device for the Bonsai server"
```

---

### Task 6: Mesures et choix de la variante

**Files:**
- Modify: `scripts/lib/Bonsai.psm1` (ajout avant `Export-ModuleMember`)
- Create: `scripts/bench.ps1`
- Create: `bench/results.csv` (produit par le script)
- Modify: `config/model.json` (clés `backend` et `ctxSize`)

**Interfaces:**
- Consumes: tout le module ; les binaires des variantes validées.
- Produces:
  - `Get-GpuMemoryMB` → `@{Dedicated=<double>; Shared=<double>}` (somme sur toutes les cartes)
  - `Get-GpuTotalMB` → `[double]` VRAM de la plus grosse carte
  - `bench/results.csv` avec les colonnes `date,tag,backend,ctx,loaded,layers_offloaded,layers_total,prompt_tps,gen_tps,vram_used_mb,vram_free_mb,shared_delta_mb,spill,ram_mb`

- [ ] **Step 1: Ajouter les fonctions de mesure mémoire au module**

Dans `scripts/lib/Bonsai.psm1`, avant `Export-ModuleMember` :

```powershell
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
```

- [ ] **Step 2: Vérifier les deux fonctions sur la machine**

Run:
```powershell
Import-Module D:\boulot\ai_local\scripts\lib\Bonsai.psm1 -Force
Get-GpuTotalMB; (Get-GpuMemoryMB).Dedicated
```
Expected: environ `16282` puis une valeur positive inférieure (VRAM utilisée par le bureau).

- [ ] **Step 3: Écrire `scripts/bench.ps1`**

```powershell
param(
    [string[]]$Backends = @('cpu', 'hip', 'vulkan'),
    [int[]]$CtxSizes = @(32768, 65536, 131072)
)
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot\lib\Bonsai.psm1" -Force

$cfg = Get-BonsaiConfig
$root = Get-BonsaiRoot
$csv = Join-Path $root 'bench\results.csv'
New-Item -ItemType Directory -Force (Split-Path $csv) | Out-Null
$totalMB = Get-GpuTotalMB

$lines = 1..150 | ForEach-Object { "def f_$_(x): return x * $_ + 1" }
$prompt = ($lines -join "`n") + "`n`nResume en une phrase ce que font ces fonctions."

function R($v) { "$([math]::Round([double]$v, 1))" }

foreach ($b in $Backends) {
    if (-not (Test-Path (Get-BackendExe -Backend $b))) { Write-Host "Ignore $b : non compile"; continue }
    foreach ($ctx in $CtxSizes) {
        $logDir = Join-Path $root "build\$b\logs"
        $before = Get-GpuMemoryMB
        $row = [ordered]@{
            date = (Get-Date -Format 's'); tag = $cfg.fork.tag; backend = $b; ctx = $ctx; loaded = 'False'
            layers_offloaded = 0; layers_total = 0; prompt_tps = ''; gen_tps = ''
            vram_used_mb = ''; vram_free_mb = ''; shared_delta_mb = ''; spill = ''; ram_mb = ''
        }
        $proc = Start-BonsaiServer -Config $cfg -Backend $b -CtxSize $ctx -LogDir $logDir
        try {
            if (Wait-ServerReady -Process $proc -Port $cfg.port) {
                $row.loaded = 'True'
                $off = Get-OffloadInfo -LogText (Get-Content (Join-Path $logDir 'server.err.log') -Raw)
                if ($off) { $row.layers_offloaded = $off.Offloaded; $row.layers_total = $off.Total }
                $r = Invoke-BonsaiChat -Port $cfg.port -Prompt $prompt -MaxTokens 256
                $after = Get-GpuMemoryMB
                $proc.Refresh()
                $sharedDelta = $after.Shared - $before.Shared
                $row.prompt_tps = R $r.timings.prompt_per_second
                $row.gen_tps = R $r.timings.predicted_per_second
                $row.vram_used_mb = R $after.Dedicated
                $row.vram_free_mb = R ($totalMB - $after.Dedicated)
                $row.shared_delta_mb = R $sharedDelta
                $row.spill = "$($sharedDelta -gt 512)"
                $row.ram_mb = R ($proc.WorkingSet64 / 1MB)
            }
        } finally {
            Stop-BonsaiServer -Process $proc
        }
        [pscustomobject]$row | Export-Csv -Path $csv -Append -NoTypeInformation -Encoding ASCII
        Write-Host "$b ctx=$ctx charge=$($row.loaded) gen=$($row.gen_tps) t/s vram_libre=$($row.vram_free_mb) Mo debordement=$($row.spill)"
        Start-Sleep -Seconds 3
        if ($row.loaded -ne 'True') { break }
    }
}

$tag = $cfg.fork.tag
$best = Select-BestRow -Rows @(Import-Csv $csv | Where-Object { $_.tag -eq $tag })
if ($best) { Write-Host "RECOMMANDATION : backend=$($best.backend) ctxSize=$($best.ctx) ($($best.gen_tps) t/s)" }
else { Write-Host 'AUCUNE variante GPU exploitable : ouvrir le sous-projet 2' }
```

- [ ] **Step 4: Essai court sur la référence cpu**

Run: `powershell -File D:\boulot\ai_local\scripts\bench.ps1 -Backends cpu -CtxSizes 32768`
Expected: une ligne `cpu ctx=32768 charge=True gen=<nombre> t/s ...`, puis `AUCUNE variante GPU exploitable` (normal : seul le cpu a été mesuré). `bench\results.csv` contient un en-tête et une ligne, avec des points comme séparateurs décimaux.

- [ ] **Step 5: Mesurer les variantes GPU validées**

Fermer les applications gourmandes en VRAM (navigateur, jeux). Ne passer que les variantes dont `check.ps1` a rendu `VALIDE`.

Run: `powershell -File D:\boulot\ai_local\scripts\bench.ps1 -Backends hip,vulkan`
Expected: une ligne par couple variante/contexte, puis une ligne `RECOMMANDATION : backend=... ctxSize=...`.

- [ ] **Step 6: Appliquer le choix ou ouvrir le sous-projet 2**

- Si une recommandation est affichée : écrire son `backend` et son `ctxSize` dans `config/model.json`. Si son débit est inférieur à 15 t/s, le signaler à l'utilisateur : l'assistant fonctionne, mais le sous-projet 2 est justifié.
- Si `AUCUNE variante GPU exploitable` : s'arrêter ici, présenter à l'utilisateur le contenu de `bench\results.csv` et les verdicts de `check.ps1`, et proposer d'ouvrir le sous-projet 2. Ne pas poursuivre vers la tâche 7 en variante `cpu` sans son accord, la spec exigeant le GPU.

- [ ] **Step 7: Lancer les tests**

Run: `Invoke-Pester D:\boulot\ai_local\tests`
Expected: `Passed: 23 Failed: 0`.

- [ ] **Step 8: Commit**

```powershell
git -C D:\boulot\ai_local add scripts bench/results.csv config/model.json
git -C D:\boulot\ai_local commit -m "Add benchmark script and record first measurements"
```

---

### Task 7: Serveur et branchement d'OpenCode

**Files:**
- Create: `scripts/serve.ps1`
- Create: `opencode.json`
- Modify: `tests/Bonsai.Tests.ps1` (ajout en fin de fichier)

**Interfaces:**
- Consumes: `Get-BonsaiConfig`, `Start-BonsaiServer`, `Wait-ServerReady`, `Stop-BonsaiServer`, `Get-OffloadInfo` ; la config finalisée à la tâche 6.
- Produces: un serveur sur `http://127.0.0.1:8080/v1` exposant le modèle `bonsai` ; le fournisseur OpenCode `bonsai-local`.

- [ ] **Step 1: Ajouter le test de cohérence qui échoue**

À la fin de `tests/Bonsai.Tests.ps1` :

```powershell
Describe 'opencode.json' {
    $root = Get-BonsaiRoot
    $cfg = Get-BonsaiConfig
    $oc = Get-Content (Join-Path $root 'opencode.json') -Raw | ConvertFrom-Json
    $prov = $oc.provider.'bonsai-local'
    It 'pointe sur le serveur local au bon port' {
        $prov.options.baseURL | Should Be "http://127.0.0.1:$($cfg.port)/v1"
    }
    It 'declare le meme contexte que le serveur' {
        $prov.models.($cfg.alias).limit.context | Should Be $cfg.ctxSize
    }
    It 'selectionne le modele local par defaut' {
        $oc.model | Should Be "bonsai-local/$($cfg.alias)"
    }
}
```

- [ ] **Step 2: Lancer les tests et constater l'échec**

Run: `Invoke-Pester D:\boulot\ai_local\tests`
Expected: le bloc `opencode.json` échoue (fichier introuvable).

- [ ] **Step 3: Écrire `opencode.json`**

Remplacer `32768` par la valeur de `ctxSize` retenue à la tâche 6 si elle diffère.

```json
{
  "$schema": "https://opencode.ai/config.json",
  "provider": {
    "bonsai-local": {
      "npm": "@ai-sdk/openai-compatible",
      "name": "Bonsai (local)",
      "options": { "baseURL": "http://127.0.0.1:8080/v1" },
      "models": {
        "bonsai": {
          "name": "Ternary Bonsai 2 27B (local)",
          "limit": { "context": 32768, "output": 16384 }
        }
      }
    }
  },
  "model": "bonsai-local/bonsai"
}
```

- [ ] **Step 4: Lancer les tests et constater la réussite**

Run: `Invoke-Pester D:\boulot\ai_local\tests`
Expected: `Passed: 26 Failed: 0`.

- [ ] **Step 5: Écrire `scripts/serve.ps1`**

```powershell
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot\lib\Bonsai.psm1" -Force

$cfg = Get-BonsaiConfig
$logDir = Join-Path (Get-BonsaiRoot) 'build\serve-logs'
$proc = Start-BonsaiServer -Config $cfg -Backend $cfg.backend -LogDir $logDir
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
    Write-Host "Pret : http://127.0.0.1:$($cfg.port)/v1  (modele '$($cfg.alias)')  Ctrl+C pour arreter"
    $proc.WaitForExit()
} finally {
    Stop-BonsaiServer -Process $proc
}
```

- [ ] **Step 6: Démarrer le serveur et l'interroger**

Dans un premier terminal :

Run: `powershell -File D:\boulot\ai_local\scripts\serve.ps1`
Expected: `Pret : http://127.0.0.1:8080/v1 ...`.

Dans un second terminal :

Run: `(Invoke-RestMethod http://127.0.0.1:8080/v1/models).data.id`
Expected: `bonsai`.

- [ ] **Step 7: Vérifier le refus d'un second serveur sur le même port**

Dans le second terminal, serveur toujours actif :

Run: `powershell -File D:\boulot\ai_local\scripts\serve.ps1`
Expected: erreur immédiate `Port 8080 deja utilise`, et le premier serveur répond toujours à la commande de l'étape 6.

- [ ] **Step 8: Valider un appel d'outil avec OpenCode**

Serveur actif. Dans le second terminal :

```powershell
New-Item -ItemType Directory -Force D:\boulot\ai_local\sandbox | Out-Null
'bonjour le monde' | Set-Content D:\boulot\ai_local\sandbox\hello.txt
Set-Location D:\boulot\ai_local
opencode run -m bonsai-local/bonsai "Lis le fichier sandbox/hello.txt puis remplace le mot bonjour par salut dans ce fichier."
Get-Content D:\boulot\ai_local\sandbox\hello.txt
```
Expected: `salut le monde`.

Si `opencode run` attend une confirmation qu'il ne peut pas recevoir, refaire le même essai dans l'interface interactive (`opencode`, puis la même demande). Si le fichier n'est pas modifié, lire dans `build\serve-logs\server.err.log` la requête reçue : absence de `tools` dans la requête = problème de configuration OpenCode ; `tools` présents mais réponse en texte libre = le gabarit du modèle ne produit pas d'appel d'outil, à signaler à l'utilisateur.

- [ ] **Step 9: Nettoyer et arrêter**

Arrêter le serveur par Ctrl+C dans le premier terminal, puis :

Run: `Remove-Item -Recurse D:\boulot\ai_local\sandbox; Get-Process llama-server -ErrorAction SilentlyContinue`
Expected: aucune sortie.

- [ ] **Step 10: Commit**

```powershell
git -C D:\boulot\ai_local add scripts/serve.ps1 opencode.json tests
git -C D:\boulot\ai_local commit -m "Add serve script and OpenCode provider for the local Bonsai model"
```

---

## Bilan à remettre à l'utilisateur

À la fin, rapporter en clair :

- le verdict de `check.ps1` pour `cpu`, `hip` et `vulkan` ;
- le tableau de `bench/results.csv` ;
- la variante et le contexte retenus, et le débit obtenu face au seuil de 15 t/s ;
- si le sous-projet 2 est justifié, et pour quel goulot précis.
