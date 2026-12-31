# Secrets Management

**Secrets moved out of this public repo (2026-12-06)** into the private repository
`johnnymo87/workstation-secrets`, encrypted with post-quantum hybrid age recipients
(`age1pq1...`, ML-KEM-768+X25519).

Do **not** commit `secrets/*.yaml` or `.sops.yaml` to `johnnymo87/workstation`; CI
enforces this via `python3 scripts/check-sops-encrypted.py --forbid`.

## Where Secrets Live

| Host | Runtime path | Source | Age identity |
|------|-------------|--------|--------------|
| `cloudbox` | `/var/lib/workstation-secrets/cloudbox.yaml` | git clone of `johnnymo87/workstation-secrets` (`0700 dev:dev`) | `/var/lib/sops-age-key.txt` (`AGE-SECRET-KEY-PQ-1`) |
| `devbox` | `/var/lib/workstation-secrets/devbox.yaml` | git clone of `johnnymo87/workstation-secrets` (`0700 dev:dev`) | `/persist/sops-age-key.txt` (`AGE-SECRET-KEY-PQ-1`) |
| `gamebox` | `/var/lib/workstation-secrets/gamebox.yaml` | pushed from devbox over Tailscale (`0600 root:root`) | `/var/lib/sops-age-key.txt` (`AGE-SECRET-KEY-PQ-1`) |

## Editing Secrets

```bash
# Pull latest secrets first
git -C /var/lib/workstation-secrets pull --ff-only

# Edit (cloudbox: /var/lib/sops-age-key.txt; devbox: /persist/sops-age-key.txt)
sudo SOPS_AGE_KEY_FILE=/var/lib/sops-age-key.txt sops /var/lib/workstation-secrets/cloudbox.yaml

# Commit and push in /var/lib/workstation-secrets, then rebuild the host:
sudo nixos-rebuild switch --flake .#cloudbox
```

### Pushing `gamebox.yaml` from devbox

`gamebox` has no git checkout of the private repo, only its own file. After
editing `/var/lib/workstation-secrets/gamebox.yaml` on `devbox`, push it over
Tailscale (pull first: a key may have been added from gamebox itself, and pushing
an older file over it breaks activation there):

```bash
ssh gamebox 'sudo install -d -m 0700 -o root -g root /var/lib/workstation-secrets'
ssh gamebox 'sudo install -m 0600 -o root -g root /dev/stdin /var/lib/workstation-secrets/gamebox.yaml' \
  < /var/lib/workstation-secrets/gamebox.yaml
```

## Rotating an Age Key (CRITICAL: always run `sops rotate -i`)

`sops updatekeys` only re-wraps the **existing** AES-256 data encryption key (DEK)
for the new recipients. Without `sops rotate -i`, newly added or rotated values
remain encrypted under the old DEK. Always run both:

1. Generate a fresh PQ-hybrid identity: `age-keygen -pq -o /tmp/new-pq-key.txt`
2. Append it to the host's keyfile (keep old key during transition), update
   `/var/lib/workstation-secrets/.sops.yaml` with the new `age1pq1...` public key
3. Re-key **and** rotate the DEK:
   ```bash
   sudo SOPS_AGE_KEY_FILE=<keyfile> sops --config /var/lib/workstation-secrets/.sops.yaml updatekeys -y /var/lib/workstation-secrets/<host>.yaml
   sudo SOPS_AGE_KEY_FILE=<keyfile> sops --config /var/lib/workstation-secrets/.sops.yaml rotate -i /var/lib/workstation-secrets/<host>.yaml
   ```
4. Deploy and verify `/run/secrets` decryption on the host. Keep the old key in
   the host's keyfile until pre-rotation NixOS boot generations age out (or are
   garbage-collected with `nix-collect-garbage -d`), otherwise rolling back to
   an older generation that decrypts store-path ciphertext will fail to mount
   `/run/secrets`.

## Rollback Caveat

Each host sets `sops.validateSopsFiles = false` and points `sops.defaultSopsFile`
at a quoted runtime path under `/var/lib/workstation-secrets/`. Secrets are
therefore **not** copied into `/nix/store` and are **not** pinned to a NixOS
generation: `nixos-rebuild switch --rollback` does not roll secrets back (revert
via `git` in `/var/lib/workstation-secrets` instead).

## Removing a Secret

Use `sops unset`, never decrypt/edit/re-encrypt — see the
[Managing Secrets](../.agents/skills/managing-secrets/SKILL.md) skill.
**Removing a secret is not revoking it:** pre-2026-12-06 ciphertext remains in
this public repo's git history permanently. Any credential ever committed here
stays valid until rotated or revoked at the provider.
