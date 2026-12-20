. "$PSScriptRoot/webdav.ps1"

function Invoke-GC {
  $items = @(Get-Listing '' -IncludeSize)
  if ('gcroots' -notin $items.Path -or 'nar' -notin $items.Path) {
    throw 'Cache is missing gcroots or nar directory'
  }
  $roots = @(Get-Listing 'gcroots/' -IncludeModified -IncludeSize)
  if (!$roots.Count) {
    Write-Host 'No GC roots found'
    Write-StepSummary @('- No GC roots found, skipped cache collection')
    return
  }
  $expiry = [DateTimeOffset]::UtcNow.AddDays(-30)
  $expiredRoots = @($roots | Where-Object { $_.Modified -lt $expiry })
  $activeRoots = @($roots | Where-Object { $_.Modified -ge $expiry })

  $all = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  $sizes = @{}
  foreach ($item in @($items) + @(Get-Listing 'nar/' -IncludeSize)) {
    $null = $all.Add($item.Path)
    $sizes[$item.Path] = $item.Size
  }
  foreach ($root in $expiredRoots) {
    $sizes[$root.Path] = $root.Size
  }
  $queue = [Collections.Generic.Queue[string]]::new()
  foreach ($root in $activeRoots) {
    $hashes = @((Invoke-Dav 'GET' $root.Path).Body -split '\s+' | Where-Object { $_ })
    if (!$hashes.Count) {
      throw "Empty GC root: $($root.Path)"
    }
    foreach ($hash in $hashes) {
      if ($hash -cnotmatch '^[0-9a-z]{32}$') {
        throw "Invalid GC root: $($root.Path)"
      }
      $queue.Enqueue($hash)
    }
  }
  $visited = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  $reachable = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  $missing = 0
  while ($queue.Count) {
    $hash = $queue.Dequeue()
    if (!$visited.Add($hash)) {
      continue
    }
    $name = "$hash.narinfo"
    # A missing entry in a successful listing is a cache miss, not a
    # reason to pin its descendants. A failed GET of a listed entry is fatal.
    if (!$all.Contains($name)) {
      $missing++
      continue
    }
    $fields = Read-NarInfo (Invoke-Dav 'GET' $name -Allowed @(200)).Body $hash
    $nar = $fields.URL
    $narSize = [long]0
    if ($all.Contains($nar) -and (![long]::TryParse($sizes[$nar], [ref]$narSize) -or $narSize -lt 0)) {
      throw "Missing or invalid size for $nar"
    }
    if ($narSize -ne [long]$fields.FileSize) {
      $missing++
      continue
    }
    $null = $reachable.Add($name)
    $null = $reachable.Add($nar)
    foreach ($reference in ($fields['References'] -split '\s+' | Where-Object { $_ })) {
      if ($reference -cnotmatch '^([0-9a-z]{32})-.+$') {
        throw "Invalid reference in $name"
      }
      $queue.Enqueue($Matches[1])
    }
  }
  $unused = @($all | Where-Object {
    $_ -cmatch '^([0-9a-z]{32}\.narinfo|nar/[0-9a-z]{32,64}\.nar(?:\.[a-z0-9]+)?)$' -and
      !$reachable.Contains($_)
  })
  $deletedBytes = [long] 0
  $expiredRootPaths = @($expiredRoots | ForEach-Object { $_.Path })
  foreach ($path in $expiredRootPaths + $unused) {
    $size = [long] 0
    if (![long]::TryParse($sizes[$path], [ref] $size) -or $size -lt 0) {
      throw "Missing or invalid size for $path"
    }
    $deletedBytes += $size
  }
  foreach ($root in $expiredRoots) {
    $null = Invoke-Dav 'DELETE' $root.Path
  }
  foreach ($item in $unused) {
    $null = Invoke-Dav 'DELETE' $item
  }
  $deletedSize = '{0:F2} MiB ({1} bytes)' -f ($deletedBytes / 1MB), $deletedBytes
  Write-Host "Found $($activeRoots.Count) active GC roots and $($visited.Count) visited paths ($missing cache misses); deleted $($expiredRoots.Count) expired roots and $($unused.Count) objects ($deletedSize)"
  Write-StepSummary @(
    "- $($activeRoots.Count) active GC roots",
    "- $($visited.Count) visited store paths ($missing cache misses)",
    "- Deleted $($expiredRoots.Count) expired roots and $($unused.Count) cache objects ($deletedSize)"
  )
}

Invoke-WithCacheLock { Invoke-GC }
