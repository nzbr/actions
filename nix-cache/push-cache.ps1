param(
  [Parameter(Mandatory)] [string] $StorePath,
  [Parameter(Mandatory)] [string] $Tag
)

. "$PSScriptRoot/webdav.ps1"

function Push-Cache {
  if ($Tag -notmatch '^[A-Za-z0-9._-]+$' -or $StorePath -notmatch '^/nix/store/([0-9a-z]{32})-.+$') {
    throw 'Invalid cache tag or store path'
  }
  $hash = $Matches[1]
  $revision = & git rev-parse HEAD
  if ($LASTEXITCODE) {
    throw 'Failed to get Git revision'
  }
  New-Collection 'gcroots/'
  $root = "gcroots/$revision-$Tag"
  $null = Invoke-Dav 'PUT' $root -Body "$hash`n"
  $credentials = @(Get-Credentials)
  $dir = Join-Path ([IO.Path]::GetTempPath()) ("nix-cache-davfs-" + [guid]::NewGuid())
  $mount = Join-Path $dir 'mount'
  $secret = Join-Path $dir 'secrets'
  $config = Join-Path $dir 'davfs2.conf'
  $null = New-Item -ItemType Directory -Path $mount -Force
  $mounted = $false
  try {
    $quoted = @($cacheUrl, $credentials[0], $credentials[1]) | ForEach-Object {
      '"' + $_.Replace('\', '\\').Replace('"', '\"') + '"'
    }
    [IO.File]::WriteAllText($secret, (($quoted -join ' ') + "`n"))
    [IO.File]::WriteAllText($config, "secrets $secret`nask_auth 0`ndelay_upload 0`nuse_locks 0`n")
    & chmod 600 $secret $config
    if ($LASTEXITCODE) {
      throw 'Failed to set credentials permissions'
    }
    & sudo chown root:root $secret $config
    if ($LASTEXITCODE) {
      throw 'Failed to set credentials owner'
    }
    $uidValue = & id -u
    $gidValue = & id -g
    & sudo mount.davfs $cacheUrl $mount '-o' "uid=$uidValue,gid=$gidValue,conf=$config"
    if ($LASTEXITCODE) {
      throw 'Failed to mount the cache'
    }
    $mounted = $true
    try {
      & nix copy --to ([uri]::new($mount).AbsoluteUri) $StorePath
      if ($LASTEXITCODE) {
        throw 'Nix cache upload failed'
      }
    } finally {
      & sudo umount $mount
      if ($LASTEXITCODE) {
        $script:keepLock = $true
        throw 'Failed to unmount the cache; the lock was left in place'
      }
      $mounted = $false
    }
    $null = Invoke-Dav 'PUT' 'nix-cache-info' -Body "StoreDir: /nix/store`nWantMassQuery: 1`nPriority: 10`n"
    Write-Host "Pushed $StorePath and created $root"
    if ($env:GITHUB_STEP_SUMMARY) {
      Add-Content $env:GITHUB_STEP_SUMMARY "- Pushed ``$StorePath`` to cache`n- Garbage collector root ``$root`` created"
    }
  } finally {
    if (!$mounted) {
      Remove-Item -Recurse -Force $dir
    }
  }
}

Invoke-WithCacheLock { Push-Cache }
