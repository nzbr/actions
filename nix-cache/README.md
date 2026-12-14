# Nix cache

The cache is stored at `https://u523435-sub5.your-storagebox.de/nix-cache`. To use it, encrypt the netrc and signing key to `nix-cache/age-recipient.pub` using `age -R`. Store them as `nix-cache/netrc.age` and `nix-cache/cache-priv-key.pem.age`, and set the age identity as the `SECRET_DECRYPTION_KEY` GitHub secret.

The install action configures the cache as a substituter in `/etc/nix/nix.conf`. The cache setup action also decrypts the signing key, and the push action mounts the cache with davfs2 so that Nix can copy the signed closure directly to it. The action creates a garbage collector root before copying the closure and unmounts the cache after the upload.

Clients must trust the public key in `cache-pub-key.pem`.

Garbage collection expires roots 30 days after they were last written.

Pushes and garbage collection use the `.lock` directory to avoid deleting paths during an upload. If a job is interrupted while holding the lock or the cache cannot be unmounted, check that no cache job or mount is still running and remove the stale directory before retrying. All writers and garbage collectors must use the same lock.
