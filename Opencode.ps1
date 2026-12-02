git pull
Invoke-Pester tests\Bonsai.Tests.ps1
.\scripts\profile.ps1 -WmmaD256 -PromptTokens 2048 -UBatch 512,1024,2048 -Depths 0,16384,49152 -Repetitions 2