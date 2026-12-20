# Nix cache

The cache is stored at `https://u523435-sub5.your-storagebox.de`. To use it, encrypt the netrc and signing key to `nix-cache/age-recipient.pub` using `age -R`. Store them as `nix-cache/netrc.age` and `nix-cache/cache-priv-key.pem.age`, and set the age identity as the `SECRET_DECRYPTION_KEY` GitHub secret.

The install action configures the cache as a substituter in `/etc/nix/nix.conf`. The cache setup action also decrypts the signing key. Pushes walk the signed closure, reuse complete objects on the Storage Box, and stop at paths available on `cache.nixos.org`. Keep both substituters enabled on clients. For missing paths Lix stages one path at a time. The action sends each NAR directly by WebDAV, then its metadata, and deletes the local NAR before packing the next path. The GC root is published last. Free staging space is checked before packing each path.

Clients must trust the public key in `cache-pub-key.pem`.

Garbage collection expires roots 30 days after they were last written. It stops walking a branch when a cache object is absent from a successful listing. Failed reads or invalid metadata abort collection before deletion.

Pushes and garbage collection use the `.lock` directory to avoid deleting paths during an upload. If a job is interrupted while holding the lock check that no cache job is still running and remove the stale directory before retrying. All writers and garbage collectors must use the same lock.
