# Goose secret masking

On devbox and cloudbox, goose replaces known credential values in tool output with
`[hidden secret: NAME]` before the model or the session store sees them. It
guards against accidents such as a filtered environment listing. Commands still
use the real values, and it is not a barrier against deliberate reading.

- **Code:** `secret_mask` in the goose fork (johnnymo87/goose). It does nothing
  unless `GOOSE_SECRET_MASK_LIST` names a list file.
- **List:** `lib/goose-secret-mask-list.nix`, built from `sops.secrets` in
  `hosts/<host>/configuration.nix`. New secrets are covered by default. Name a
  secret in `identifiers` there if its value is an id or address that belongs in
  ordinary output.
- **Not covered:** only sops secrets readable by `dev` are masked.
- **When it applies:** goose reads the variable at start, so a change to the
  list or the variable needs a `nixos-rebuild switch` and then a goose-serve
  restart (the nightly one at 03:00 ET is enough). A rotated value needs neither.
- **Unusable entries:** a missing, empty or unreadable file never stops goose.
  That entry is not masked, and goose logs a warning. Values under 16 characters
  are never masked.
- **Writing masked text back:** goose's `write` and `edit` tools refuse text that
  contains a placeholder, so the real value in the file survives. A shell command
  such as a heredoc is not checked and would put the placeholder in the file.

## Turn it off without a build

```bash
sudo mkdir -p /run/systemd/system/goose-serve.service.d
printf '[Service]\nUnsetEnvironment=GOOSE_SECRET_MASK_LIST\n' \
  | sudo tee /run/systemd/system/goose-serve.service.d/no-secret-mask.conf
sudo systemctl daemon-reload
```

It takes effect at the next goose-serve restart. `sudo systemctl restart
goose-serve` applies it at once, but cuts every running goose turn, including
the one that runs it. `systemctl show goose-serve -p UnsetEnvironment` confirms
the file is loaded.

The file is gone after a reboot, and both hosts reboot themselves weekly. To keep
masking off, also remove the `GOOSE_SECRET_MASK_LIST` line from that
host's config.

To turn it back on, delete that file, run `sudo systemctl daemon-reload`, and
restart goose-serve.

## Check that it works

```bash
systemctl show goose-serve -p Environment --value | tr ' ' '\n' | grep '^GOOSE_SECRET_MASK_LIST='
grep -rh '"secret mask: ' ~/.local/state/goose/logs/cli/
```

The first prints the list's path. The second should print nothing dated after
the last restart: a line there names a list entry goose could not use. goose
logs these after its first tool call, to that directory and not to the journal.
Neither proves masking works. For that, have a goose session run
`cat /etc/goose/mask-canary`. It holds a made-up value, and the session should
see `[hidden secret: mask_canary]`. Do this after every goose upgrade.

If an agent reports `[hidden secret: NAME]` where a harmless id should be, add
NAME to `identifiers`.
