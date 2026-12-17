<#
.SYNOPSIS
  Calls an n8n webhook protected with JWT Auth using four tokens and prints the HTTP status of each.

.DESCRIPTION
  Cases:
    1. Valid token            -> expected 200
    2. Expired token          -> expected 401/403
    3. Wrong signature        -> expected 401/403
    4. No Authorization header -> expected 401/403

  The secret is asked for without echoing it, so it does not end up in the console history.
  With the Test URL, n8n only accepts ONE call per "Listen for test event": use -PauseBetween
  and click "Listen for test event" again before each call, or publish the workflow and use the
  Production URL.

.EXAMPLE
  .\Test-WebhookJwt.ps1 -Url '<production webhook URL>'

.EXAMPLE
  .\Test-WebhookJwt.ps1 -Url '<test webhook URL>' -PauseBetween -NoProxy
#>
param(
  [Parameter(Mandatory)][string]$Url,
  [switch]$PauseBetween,
  [switch]$NoProxy
)

. (Join-Path $PSScriptRoot 'New-TestJwt.ps1')

# Windows PowerShell 5.1 may default to old TLS versions.
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$secure = Read-Host -AsSecureString 'JWT secret (same as in the n8n credential)'
$bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
try { $secret = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }

$cases = @(
  [pscustomobject]@{ Case = '1 valid token';     Token = (New-TestJwt -Secret $secret);                     Expected = '200' }
  [pscustomobject]@{ Case = '2 expired token';   Token = (New-TestJwt -Secret $secret -ExpSeconds -60);     Expected = '401/403' }
  [pscustomobject]@{ Case = '3 wrong signature'; Token = (New-TestJwt -Secret ('wrong-' + $secret));        Expected = '401/403' }
  [pscustomobject]@{ Case = '4 no token';        Token = $null;                                             Expected = '401/403' }
)

$common = @{ Uri = $Url; Method = 'Post'; ContentType = 'application/json'; UseBasicParsing = $true }
if ($NoProxy) {
  if ($PSVersionTable.PSVersion.Major -ge 7) { $common.NoProxy = $true }
  else { [System.Net.WebRequest]::DefaultWebProxy = $null }
}

$results = foreach ($c in $cases) {
  if ($PauseBetween) { Read-Host "Click 'Listen for test event' in n8n, then press Enter for case '$($c.Case)'" | Out-Null }
  $headers = @{}
  if ($c.Token) { $headers.Authorization = "Bearer $($c.Token)" }
  $body = '{"case":"' + $c.Case + '"}'
  try {
    $r = Invoke-WebRequest @common -Headers $headers -Body $body
    $status = [int]$r.StatusCode
    $detail = ($r.Content | Out-String).Trim()
  } catch {
    if ($_.Exception.Response) { $status = [int]$_.Exception.Response.StatusCode; $detail = 'rejected' }
    else { $status = 'n/a'; $detail = $_.Exception.Message }
  }
  $ok = if ($c.Expected -eq '200') { $status -eq 200 } else { $status -in 401, 403 }
  [pscustomobject]@{
    Case     = $c.Case
    Expected = $c.Expected
    Status   = $status
    Result   = if ($ok) { 'PASS' } else { 'FAIL' }
    Detail   = if ($detail.Length -gt 80) { $detail.Substring(0, 80) + '...' } else { $detail }
    Time     = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
  }
}

$secret = $null
$results | Format-Table -AutoSize
