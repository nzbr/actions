param(
  [Parameter(Mandatory)] [string] $StorePath,
  [Parameter(Mandatory)] [string] $Tag
)

. "$PSScriptRoot/webdav.ps1"

function Get-StoreHash([string] $Path) {
  if ($Path -cnotmatch '^/nix/store/([0-9abcdfghijklmnpqrsvwxyz]{32})-[^/\s]+$') {
    throw "Invalid store path: $Path"
  }
  $Matches[1]
}

function Get-UpstreamInfo([string] $Hash, [string] $Path) {
  # Do not send Storage Box credentials to the public substituter.
  $response = Invoke-Dav 'GET' "$Hash.narinfo" -BaseUrl 'https://cache.nixos.org/' -Allowed @(200, 404)
  if ($response.Status -eq 404) { return }
  $null = Read-NarInfo $response.Body $Hash $Path
  $response.Body
}

function Publish-Path([string] $Stage, [string] $Path, [long] $NarBytes, $RemoteNars) {
  $line = & df -PB1 -- $Stage | Select-Object -Last 1
  if ($LASTEXITCODE -ne 0 -or $line -notmatch '^\S+\s+\d+\s+\d+\s+(\d+)\s+\d+%') {
    throw 'Could not measure free staging space'
  }
  $available = [long]$Matches[1]
  # Lix can hold a compressor temporary file and an output copy simultaneously.
  if ($available -lt (2 * $NarBytes + 64MB)) {
    throw "Not enough staging space: $available bytes free for $Path ($NarBytes uncompressed NAR bytes)"
  }

  & nix copy --no-recursive --to ([uri]::new($Stage)).AbsoluteUri $Path
  if ($LASTEXITCODE) { throw "Could not pack $Path" }

  $hash = Get-StoreHash $Path
  $name = "$hash.narinfo"
  $infoPath = Join-Path $Stage $name
  $info = Read-NarInfo ([IO.File]::ReadAllText($infoPath)) $hash $Path
  $nar = Join-Path $Stage $info.URL
  $fileSize = (Get-Item -LiteralPath $nar).Length
  if ($fileSize -ne [long]$info.FileSize) { throw "Staged size mismatch for $($info.URL)" }
  if (!$RemoteNars.ContainsKey($info.URL) -or $RemoteNars[$info.URL] -ne $fileSize) {
    $null = Invoke-Dav 'PUT' $info.URL -UploadFile $nar -Allowed @(200, 201, 204)
    $RemoteNars[$info.URL] = $fileSize
  }
  $null = Invoke-Dav 'PUT' $name -UploadFile $infoPath -Allowed @(200, 201, 204)

  # Later paths need the reference metadata, not the uploaded bytes.
  Remove-Item -LiteralPath $nar
}

function Push-Cache {
  if ($Tag -cnotmatch '^[A-Za-z0-9._-]+$') { throw 'Invalid cache tag' }
  $hash = Get-StoreHash $StorePath
  $revision = & git rev-parse HEAD
  if ($LASTEXITCODE -or $revision -cnotmatch '^([a-f0-9]{40}|[a-f0-9]{64})$') {
    throw 'Failed to get Git revision'
  }

  $json = & nix path-info --recursive --json $StorePath
  if ($LASTEXITCODE) { throw 'Failed to inspect the Nix closure' }
  $parsed = ($json -join "`n") | ConvertFrom-Json -AsHashtable -NoEnumerate
  $closure = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
  # Lix 2.95 gives an array; older Nix variants use a dictionary keyed by path.
  if ($parsed -is [System.Collections.IDictionary]) {
    foreach ($path in $parsed.Keys) { $closure.Add($path, $parsed[$path]) }
  } else {
    foreach ($info in $parsed) { $closure.Add($info.path, $info) }
  }
  if (!$closure.ContainsKey($StorePath)) { throw 'Nix did not return the root path' }

  New-Collection 'gcroots/'
  New-Collection 'nar/'
  $remoteInfos = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($file in (Get-Listing '')) { $null = $remoteInfos.Add($file) }
  $remoteNars = [Collections.Generic.Dictionary[string, long]]::new([StringComparer]::Ordinal)
  foreach ($file in (Get-Listing 'nar/' -IncludeSize)) {
    if ($file.Path -cmatch '^nar/[0-9a-z]{32,64}\.nar(?:\.[a-z0-9]+)?$') {
      $size = [long]0
      if (![long]::TryParse($file.Size, [ref]$size) -or $size -le 0) {
        throw "Invalid size for $($file.Path)"
      }
      $remoteNars.Add($file.Path, $size)
    }
  }

  $tempRoot = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [IO.Path]::GetTempPath() }
  $stage = Join-Path $tempRoot ("nix-cache-stage-" + [guid]::NewGuid())
  $null = New-Item -ItemType Directory -Path $stage
  $oldTmp = $env:TMPDIR
  try {
    $env:TMPDIR = $stage
    $plan = [Collections.Generic.List[string]]::new()
    $work = [Collections.Generic.Stack[object]]::new()
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $pending = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $localCount = $upstreamCount = 0
    $totalNarBytes = [long]0
    $work.Push(@{ Path = $StorePath; Post = $false })
    while ($work.Count) {
      $node = $work.Pop()
      $path = $node.Path
      if ($node.Post) {
        $null = $pending.Remove($path)
        $null = $seen.Add($path)
        if ($node.Upload) {
          $plan.Add($path)
          $totalNarBytes += [long]$closure[$path].narSize
        }
        continue
      }
      if ($seen.Contains($path)) { continue }
      if (!$pending.Add($path)) { throw "Cycle in Nix references at $path" }
      $pathHash = Get-StoreHash $path
      $item = $closure[$path]
      if ($null -eq $item -or $item.valid -eq $false -or [long]$item.narSize -le 0 -or !$item.Contains('references')) {
        throw "Missing or invalid Nix path info for $path"
      }
      $name = "$pathHash.narinfo"
      $local = $false
      if ($remoteInfos.Contains($name)) {
        $body = (Invoke-Dav 'GET' $name -Allowed @(200)).Body
        $info = Read-NarInfo $body $pathHash $path
        if ($remoteNars.ContainsKey($info.URL) -and $remoteNars[$info.URL] -eq [long]$info.FileSize) {
          [IO.File]::WriteAllText((Join-Path $stage $name), $body)
          $local = $true
          $localCount++
        }
      }
      # Check upstream only if the Storage Box has no .narinfo for this path.
      # If the .narinfo exists but its NAR is missing or incomplete, re-upload it.
      if (!$local -and !$remoteInfos.Contains($name)) {
        $body = Get-UpstreamInfo $pathHash $path
        if ($body) {
          [IO.File]::WriteAllText((Join-Path $stage $name), $body)
          $upstreamCount++
          $null = $pending.Remove($path)
          $null = $seen.Add($path)
          continue
        }
      }

      $work.Push(@{ Path = $path; Post = $true; Upload = !$local })
      foreach ($ref in $item.references) {
        if ($ref -cne $path) { $work.Push(@{ Path = $ref; Post = $false }) }
      }
    }
    Write-Host "Cache plan: $localCount on Storage Box, $upstreamCount upstream boundaries, $($plan.Count) to pack ($totalNarBytes uncompressed NAR bytes)"

    foreach ($path in $plan) {
      Publish-Path $stage $path ([long]$closure[$path].narSize) $remoteNars
    }

    $null = Invoke-Dav 'PUT' 'nix-cache-info' -Body "StoreDir: /nix/store`nWantMassQuery: 1`nPriority: 10`n"
    $root = "gcroots/$revision-$Tag"
    $null = Invoke-Dav 'PUT' $root -Body "$hash`n"
    Write-Host "Published $StorePath and created $root"
    Write-StepSummary @(
      "- Uploaded $($plan.Count) store paths ($localCount already on Storage Box, $upstreamCount upstream boundaries)",
      "- Garbage collector root ``$root`` created"
    )
  } finally {
    $env:TMPDIR = $oldTmp
    Remove-Item -LiteralPath $stage -Recurse -Force
  }
}

Invoke-WithCacheLock { Push-Cache }
