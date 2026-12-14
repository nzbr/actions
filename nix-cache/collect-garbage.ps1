. "$PSScriptRoot/webdav.ps1"

function Invoke-GC {
  $items = @(Get-Listing '')
  if ('gcroots' -notin $items -or 'nar' -notin $items) {
    throw 'Cache is missing gcroots or nar directory'
  }
  $roots = @(Get-Listing 'gcroots/' -IncludeModified)
  if (!$roots.Count) {
    Write-Host 'No GC roots found'
    Write-StepSummary @('- No GC roots found, skipped cache collection')
    return
  }
  $expiry = [DateTimeOffset]::UtcNow.AddDays(-30)
  $expiredRoots = @($roots | Where-Object { $_.Modified -lt $expiry })
  $activeRoots = @($roots | Where-Object { $_.Modified -ge $expiry })

  $all = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($item in @($items) + @(Get-Listing 'nar/')) {
    $null = $all.Add($item)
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
  while ($queue.Count) {
    $hash = $queue.Dequeue()
    if (!$visited.Add($hash)) {
      continue
    }
    $name = "$hash.narinfo"
    $fields = @{}
    foreach ($line in ((Invoke-Dav 'GET' $name).Body -split "`n")) {
      if ($line -match '^([^:]+):\s*(.*)$') {
        $fields[$Matches[1]] = $Matches[2].TrimEnd("`r")
      }
    }
    $nar = $fields['URL']
    if ($nar -cnotmatch '^nar/[0-9a-z]{32,64}\.nar(?:\.[a-z0-9]+)?$' -or !$all.Contains($name) -or !$all.Contains($nar)) {
      throw "Missing or invalid cache object for $name"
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
  foreach ($root in $expiredRoots) {
    $null = Invoke-Dav 'DELETE' $root.Path
  }
  foreach ($item in $unused) {
    $null = Invoke-Dav 'DELETE' $item
  }
  Write-Host "Found $($activeRoots.Count) active GC roots and $($visited.Count) reachable paths; deleted $($expiredRoots.Count) expired roots and $($unused.Count) objects"
  Write-StepSummary @(
    "- $($activeRoots.Count) active GC roots",
    "- $($visited.Count) reachable store paths",
    "- Deleted $($expiredRoots.Count) expired roots and $($unused.Count) cache objects"
  )
}

Invoke-WithCacheLock { Invoke-GC }
