$ErrorActionPreference = 'Stop'
$cacheUrl = 'https://u523435-sub5.your-storagebox.de/nix-cache/'
$netrcFile = '/etc/nix/storagebox-netrc'

function Invoke-Dav {
  param(
    [string] $Method,
    [string] $Path = '',
    [string] $Body,
    [string[]] $Headers = @(),
    [int[]] $Allowed = @(200, 201, 204, 207)
  )
  $file = [IO.Path]::GetTempFileName()
  $inputFile = $null
  try {
    $arguments = @(
      '--netrc-file', $netrcFile,
      '--silent', '--show-error',
      '--max-time', '120',
      '--output', $file,
      '--write-out', '%{http_code}',
      '--request', $Method
    )
    foreach ($header in $Headers) {
      $arguments += @('--header', $header)
    }
    if ($PSBoundParameters.ContainsKey('Body')) {
      $inputFile = [IO.Path]::GetTempFileName()
      [IO.File]::WriteAllText($inputFile, $Body, [Text.UTF8Encoding]::new($false))
      $arguments += @('--upload-file', $inputFile)
    }
    $code = & curl @arguments ($cacheUrl + $Path)
    if ($LASTEXITCODE -ne 0 -or [int]$code -notin $Allowed) {
      throw "WebDAV $Method $Path failed (HTTP $code)"
    }
    return @{ Status = [int]$code; Body = [IO.File]::ReadAllText($file) }
  } finally {
    Remove-Item -Force $file
    if ($inputFile) {
      Remove-Item -Force $inputFile
    }
  }
}

function New-Collection([string] $Path) {
  $null = Invoke-Dav 'MKCOL' $Path -Allowed @(201, 405)
}

function Get-Listing {
  param(
    [string] $Path,
    [switch] $IncludeModified,
    [switch] $IncludeSize
  )
  [xml] $response = (Invoke-Dav 'PROPFIND' $Path -Headers @('Depth: 1')).Body
  $prefix = ([uri]$cacheUrl).AbsolutePath
  foreach ($item in $response.SelectNodes('//*[local-name()="response"]/*[local-name()="href"]')) {
    $href = [uri]::UnescapeDataString(([uri]::new([uri]$cacheUrl, $item.InnerText)).AbsolutePath)
    if (!$href.StartsWith($prefix, [StringComparison]::Ordinal)) {
      throw 'WebDAV response outside cache directory'
    }
    $name = $href.Substring($prefix.Length).TrimEnd('/')
    if ($name -and $name -ne $Path.TrimEnd('/')) {
      if ($IncludeModified -or $IncludeSize) {
        $properties = @{ Path = $name }
        if ($IncludeModified) {
          $modified = $item.ParentNode.SelectSingleNode('*[local-name()="propstat"][contains(*[local-name()="status"], " 200 ")]/*[local-name()="prop"]/*[local-name()="getlastmodified"]')
          $date = [DateTimeOffset]::MinValue
          if (!$modified -or ![DateTimeOffset]::TryParseExact(
            $modified.InnerText,
            'r',
            [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::AssumeUniversal,
            [ref] $date
          )) {
            throw "Missing or invalid modification time for $name"
          }
          $properties.Modified = $date
        }
        if ($IncludeSize) {
          $size = $item.ParentNode.SelectSingleNode('*[local-name()="propstat"][contains(*[local-name()="status"], " 200 ")]/*[local-name()="prop"]/*[local-name()="getcontentlength"]')
          $properties.Size = if ($size) { $size.InnerText } else { $null }
        }
        [PSCustomObject] $properties
      } else {
        $name
      }
    }
  }
}

function Get-Credentials {
  $tokens = [regex]::Matches([IO.File]::ReadAllText($netrcFile), '"(?:\\.|[^"\\])*"|[^\s]+') | ForEach-Object {
    $value = $_.Value
    if ($value.StartsWith('"')) {
      [regex]::Unescape($value.Substring(1, $value.Length - 2))
    } else {
      $value
    }
  }
  $hostName = ([uri]$cacheUrl).Host
  $current = $null
  $login = $null
  $password = $null
  for ($i = 0; $i -lt $tokens.Count - 1; $i += 2) {
    switch ($tokens[$i]) {
      'machine' {
        if ($current -eq $hostName -and $login -and $password) {
          return @($login, $password)
        }
        $current = $tokens[$i + 1]
        $login = $null
        $password = $null
      }
      'login' { $login = $tokens[$i + 1] }
      'password' { $password = $tokens[$i + 1] }
    }
  }
  if ($current -eq $hostName -and $login -and $password) {
    return @($login, $password)
  }
  throw 'No credentials for the Storage Box in the netrc file'
}

function Write-StepSummary {
  param([string[]] $Lines)

  if ($env:GITHUB_STEP_SUMMARY) {
    Add-Content -Path $env:GITHUB_STEP_SUMMARY -Value $Lines -Encoding utf8
  }
}

function Invoke-WithCacheLock {
  param([scriptblock] $Action)

  New-Collection ''
  $script:keepLock = $false
  $locked = $false
  for ($i = 0; $i -lt 120; $i++) {
    $result = Invoke-Dav 'MKCOL' '.lock/' -Allowed @(201, 405)
    if ($result.Status -eq 201) {
      $locked = $true
      break
    }
    Start-Sleep -Seconds 5
  }
  if (!$locked) {
    throw 'Cache lock is still held; check for running jobs or a stale .lock directory'
  }
  try {
    & $Action
  } finally {
    if (!$script:keepLock) {
      $null = Invoke-Dav 'DELETE' '.lock/'
    }
  }
}
