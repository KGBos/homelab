$ErrorActionPreference = "Stop"

if ($env:SSH_ORIGINAL_COMMAND -ne "shutdown") {
    Write-Error -ErrorAction Continue "Rejected command"
    exit 64
}

shutdown.exe /s /t 0 /f /d p:0:0 /c "Shutdown requested by UpSnap on Core"
