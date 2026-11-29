$ErrorActionPreference = "Stop"

$keyFile = "C:\ProgramData\ssh\administrators_authorized_keys"
$backupFile = "C:\ProgramData\ssh\administrators_authorized_keys.pre-upsnap-20260729"
$publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIItBiJdzjuW74OAAcTKYGmgM9wogb9LZDPopGqWMOg7h upsnap-shutdown@core"
$forcedOptions = 'restrict,command="powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File C:/ProgramData/ssh/upsnap-shutdown.ps1"'
$entry = "$forcedOptions $publicKey"

if (-not (Test-Path $backupFile)) {
    Copy-Item -LiteralPath $keyFile -Destination $backupFile
}

if (-not (Select-String -LiteralPath $keyFile -SimpleMatch "upsnap-shutdown@core" -Quiet)) {
    Add-Content -LiteralPath $keyFile -Value $entry -Encoding ascii
}

icacls.exe $keyFile /inheritance:r /grant "Administrators:F" /grant "SYSTEM:F" | Out-Null

& "C:\Windows\System32\OpenSSH\sshd.exe" -t
if ($LASTEXITCODE -ne 0) {
    throw "sshd configuration validation failed"
}

Write-Output "Restricted UpSnap key installed and sshd configuration validated."
