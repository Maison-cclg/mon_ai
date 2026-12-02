param([Parameter(Mandatory)][ValidateSet('cpu', 'vulkan', 'hip')][string]$Backend)
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot\lib\Bonsai.psm1" -Force

$root = Get-BonsaiRoot
$src = Join-Path $root 'vendor\llama.cpp'
$out = Join-Path $root "build\$Backend"
if (-not (Test-Path (Join-Path $src 'CMakeLists.txt'))) { throw 'Sources absentes : lancer scripts\fetch.ps1' }
$running = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Path -and $_.Path.StartsWith($out, [StringComparison]::OrdinalIgnoreCase) })
if ($running.Count -gt 0) {
    throw "Binaires de $Backend en cours d'utilisation ($(($running | ForEach-Object { "$($_.Name) pid $($_.Id)" }) -join ', ')) : les arreter avant de compiler"
}

$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$vs = & $vswhere -latest -products * -version '[17.0,18.0)' -property installationPath
if (-not $vs) { throw 'Visual Studio 2022 introuvable' }
$vcvars = Join-Path $vs 'VC\Auxiliary\Build\vcvars64.bat'
$cmakeDir = Join-Path $vs 'Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin'
$ninjaDir = Join-Path $vs 'Common7\IDE\CommonExtensions\Microsoft\CMake\Ninja'

$flags = @('-G Ninja', '-DCMAKE_BUILD_TYPE=Release', '-DLLAMA_BUILD_TESTS=OFF', '-DLLAMA_BUILD_EXAMPLES=OFF')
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
    "cmake --build `"$out`" --target llama-server llama-cli llama-completion llama-bench llama-perplexity || exit /b 1"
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
