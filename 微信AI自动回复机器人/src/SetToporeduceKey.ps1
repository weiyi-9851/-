$ErrorActionPreference = "Stop"
$secureKey = Read-Host "Paste your Toporeduce API token (input is hidden)" -AsSecureString
$pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secureKey)
try {
    $plainKey = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer)
    if ([string]::IsNullOrWhiteSpace($plainKey) -or $plainKey.Length -lt 10) {
        throw "The value does not look like a valid API token. Nothing was saved."
    }
    [Environment]::SetEnvironmentVariable("TOPOREDUCE_API_KEY", $plainKey, "User")
    Write-Host "TOPOREDUCE_API_KEY was saved to your Windows user environment."
    Write-Host "You can now run the API connection test."
}
finally {
    if ($pointer -ne [IntPtr]::Zero) {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer)
    }
    $plainKey = $null
}

