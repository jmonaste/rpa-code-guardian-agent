# Paste-into-console version of the JWT webhook test (no script execution needed).
# 1. Put your webhook URL in $url.
# 2. $pause = $true when using the Test URL (click "Listen for test event" before each case).
# 3. Copy the whole block and paste it into a PowerShell console.

$url = '<webhook URL>'
$pause = $true

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
function B64u([byte[]]$b) { [Convert]::ToBase64String($b).TrimEnd('=').Replace('+','-').Replace('/','_') }
function New-TestJwt([string]$s, [int]$exp = 3600) {
  $e = [Text.Encoding]::UTF8; $n = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  $d = (B64u $e.GetBytes('{"alg":"HS256","typ":"JWT"}')) + '.' + (B64u $e.GetBytes('{"sub":"webhook-jwt-test","iat":' + $n + ',"exp":' + ($n + $exp) + '}'))
  $h = New-Object Security.Cryptography.HMACSHA256 (, $e.GetBytes($s))
  "$d." + (B64u $h.ComputeHash($e.GetBytes($d)))
}
$sec = Read-Host -AsSecureString 'Secret'
$secret = [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec))
$cases = @(
  @{ Case = '1 valid';           Token = (New-TestJwt $secret) },
  @{ Case = '2 expired';         Token = (New-TestJwt $secret -60) },
  @{ Case = '3 wrong signature'; Token = (New-TestJwt "wrong-$secret") },
  @{ Case = '4 no token';        Token = $null }
)
foreach ($c in $cases) {
  if ($pause) { Read-Host "Click 'Listen for test event', then press Enter ($($c.Case))" | Out-Null }
  $hdr = @{}; if ($c.Token) { $hdr.Authorization = "Bearer $($c.Token)" }
  try { $r = Invoke-WebRequest -Uri $url -Method Post -Headers $hdr -Body '{"test":1}' -ContentType 'application/json' -UseBasicParsing; "$($c.Case): $($r.StatusCode)" }
  catch { if ($_.Exception.Response) { "$($c.Case): $([int]$_.Exception.Response.StatusCode)" } else { "$($c.Case): ERROR $($_.Exception.Message)" } }
}
$secret = $null
