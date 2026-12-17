<#
.SYNOPSIS
  Creates an HS256 JSON Web Token (JWT) for testing an n8n webhook with JWT Auth.

.DESCRIPTION
  Builds the token by hand (header.payload.signature, base64url, HMAC-SHA256),
  so no module or internet access is needed. Works on Windows PowerShell 5.1 and PowerShell 7.

  The secret must be the same one stored in the n8n "JWT Auth" credential
  (Key Type = Passphrase, Algorithm = HS256).

.EXAMPLE
  . .\New-TestJwt.ps1                         # load the function
  New-TestJwt -Secret '<secret>'                # valid for 1 hour
  New-TestJwt -Secret '<secret>' -ExpSeconds -60  # already expired

.EXAMPLE
  .\New-TestJwt.ps1 -Secret '<secret>'          # run as a script: prints a valid token
#>
param(
  [string]$Secret,
  [int]$ExpSeconds = 3600,
  [string]$Subject = 'webhook-jwt-test'
)

function ConvertTo-Base64Url([byte[]]$Bytes) {
  [Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

function New-TestJwt {
  param(
    [Parameter(Mandatory)][string]$Secret,
    [int]$ExpSeconds = 3600,
    [string]$Subject = 'webhook-jwt-test'
  )
  $enc = [Text.Encoding]::UTF8
  $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  $header  = '{"alg":"HS256","typ":"JWT"}'
  $payload = '{"sub":"' + $Subject + '","iat":' + $now + ',"exp":' + ($now + $ExpSeconds) + '}'
  $data = (ConvertTo-Base64Url $enc.GetBytes($header)) + '.' + (ConvertTo-Base64Url $enc.GetBytes($payload))
  $hmac = New-Object System.Security.Cryptography.HMACSHA256 (, $enc.GetBytes($Secret))
  try {
    $signature = ConvertTo-Base64Url $hmac.ComputeHash($enc.GetBytes($data))
  } finally {
    $hmac.Dispose()
  }
  "$data.$signature"
}

# Run as a script (not dot-sourced) with -Secret: print one token.
if ($MyInvocation.InvocationName -ne '.' -and $Secret) {
  New-TestJwt -Secret $Secret -ExpSeconds $ExpSeconds -Subject $Subject
}
