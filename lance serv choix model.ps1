
cd d:\boulot\ai_local
git pull
# .\scripts\serve.ps1 -Lan -Model gemma

#.\scripts\serve.ps1 -Lan
#netsh advfirewall firewall add rule name="Model Manager 8081" dir=in action=allow protocol=TCP localport=8081
#netsh http add urlacl url=http://+:8081/ "sddl=D:(A;;GX;;;S-1-1-0)"
.\scripts\model-manager.ps1