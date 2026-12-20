$ErrorActionPreference = 'Stop'
$cacheUrl = 'https://u523435-sub5.your-storagebox.de/'
$netrcFile = '/etc/nix/storagebox-netrc'

function Invoke-Dav {
  param(
    [string] $Method,
    [string] $Path = '',
    [string] $Body,
    [string] $UploadFile,
    [string] $BaseUrl = $cacheUrl,
    [string[]] $Headers = @(),
    [int[]] $Allowed = @(200, 201, 204, 207)
  )
  $file = [IO.Path]::GetTempFileName()
  $inputFile = $null
  try {
    $arguments = @(
      '--disable', '--silent', '--show-error',
      '--connect-timeout', '15',
      '--max-time', $(if ($UploadFile) { '900' } else { '120' }),
      '--output', $file,
      '--write-out', '%{http_code}',
      '--request', $Method
    )
    if ($BaseUrl -ceq $cacheUrl) {
      $arguments += @('--netrc-file', $netrcFile)
    }
    # Repeating GET or a file PUT for the same object is safe. Do not retry
    # MKCOL: the first request might already have acquired the shared lock.
    if ($Method -in @('GET', 'PUT', 'PROPFIND')) {
      $arguments += @('--retry', '2', '--retry-connrefused', '--retry-max-time', '1800')
    }
    foreach ($header in $Headers) {
      $arguments += @('--header', $header)
    }
    if ($PSBoundParameters.ContainsKey('UploadFile')) {
      if ($PSBoundParameters.ContainsKey('Body') -or $Method -ne 'PUT') {
        throw 'UploadFile requires PUT and cannot be combined with Body'
      }
      $arguments += @('--upload-file', $UploadFile)
    } elseif ($PSBoundParameters.ContainsKey('Body')) {
      $inputFile = [IO.Path]::GetTempFileName()
      [IO.File]::WriteAllText($inputFile, $Body, [Text.UTF8Encoding]::new($false))
      $arguments += @('--upload-file', $inputFile)
    }
    $code = & curl @arguments ($BaseUrl + $Path)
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
  [xml] $response = (Invoke-Dav 'PROPFIND' $Path -Headers @('Depth: 1') -Allowed @(207)).Body
  if ($response.DocumentElement.LocalName -cne 'multistatus' -or
      $response.DocumentElement.NamespaceURI -cne 'DAV:') {
    throw "Invalid WebDAV listing for $Path"
  }
  $rows = $response.SelectNodes('/*[local-name()="multistatus"]/*[local-name()="response"]')
  if (!$rows.Count) { throw "Empty WebDAV response for $Path" }
  foreach ($row in $rows) {
    if (!$row.SelectSingleNode('*[local-name()="href"]') -or
        $row.SelectSingleNode('*[local-name()="status"][not(contains(., " 200 "))]') -or
        !$row.SelectSingleNode('*[local-name()="propstat"]/*[local-name()="status"][contains(., " 200 ")]')) {
      throw "Incomplete WebDAV listing for $Path"
    }
  }
  $prefix = ([uri]$cacheUrl).AbsolutePath
  $hasCollection = $false
  $paths = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($row in $rows) {
    $item = $row.SelectSingleNode('*[local-name()="href"]')
    $href = [uri]::UnescapeDataString(([uri]::new([uri]$cacheUrl, $item.InnerText)).AbsolutePath)
    if (!$href.StartsWith($prefix, [StringComparison]::Ordinal)) {
      throw 'WebDAV response outside cache directory'
    }
    $name = $href.Substring($prefix.Length).TrimEnd('/')
    if (!$paths.Add($name)) { throw "Duplicate entry in WebDAV listing for $Path" }
    if ($name -ceq $Path.TrimEnd('/')) {
      $hasCollection = $true
    } elseif (!$name -or !$name.StartsWith($Path, [StringComparison]::Ordinal) -or
        $name.Substring($Path.Length).Contains('/')) {
      throw "Invalid child in WebDAV listing for $Path"
    } else {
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
  if (!$hasCollection) { throw "WebDAV listing omits its collection: $Path" }
}

function Read-NarInfo([string] $Body, [string] $Hash, [string] $ExpectedPath) {
  $fields = @{}
  foreach ($line in ($Body -split "`n")) {
    if ($line -cmatch '^([^:]+):[ 	]*(.*)$') {
      $fields[$Matches[1]] = $Matches[2].TrimEnd("`r")
    }
  }
  $size = [long]0
  if ($fields.StorePath -cnotmatch '^/nix/store/([0-9a-z]{32})-[^/\s]+$' -or
      $Matches[1] -cne $Hash -or ($ExpectedPath -and $fields.StorePath -cne $ExpectedPath) -or
      $fields.URL -cnotmatch '^nar/[0-9a-z]{32,64}\.nar(?:\.[a-z0-9]+)?$' -or
      ![long]::TryParse($fields.FileSize, [ref]$size) -or $size -le 0) {
    throw "Invalid cache metadata for $Hash.narinfo"
  }
  # A leaf narinfo can omit References altogether (e.g. cache.nixos.org).
  if (!$fields.ContainsKey('References')) { $fields.References = '' }
  $fields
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
    $null = Invoke-Dav 'DELETE' '.lock/'
  }
}
