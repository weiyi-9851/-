$ErrorActionPreference = "Stop"
$secureKey = Read-Host "Paste your anxiii API key (input is hidden)" -AsSecureString
$pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secureKey)
try {
    $plainKey = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer)
    if ([string]::IsNullOrWhiteSpace($plainKey) -or $plainKey.Length -lt 10) {
        throw "The value does not look like a valid API key. Nothing was saved."
    }
    [Environment]::SetEnvironmentVariable("ANXIII_API_KEY", $plainKey, "User")
    Write-Host "ANXIII_API_KEY was saved to your Windows user environment."
    Write-Host "Return to Codex so the model list and connection can be tested."
}
finally {
    if ($pointer -ne [IntPtr]::Zero) {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer)
    }
    $plainKey = $null
}
