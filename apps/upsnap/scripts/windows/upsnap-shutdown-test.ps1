$ErrorActionPreference = "Stop"

if ($env:SSH_ORIGINAL_COMMAND -ne "shutdown") {
    Write-Error -ErrorAction Continue "Rejected command"
    exit 64
}

Write-Output "UPSNAP_SHUTDOWN_RESTRICTION_OK"
