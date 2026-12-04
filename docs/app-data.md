# App secrets and volumes

Code: [service/apps/data.odin](../src/hub/service/apps/data.odin) (the Hub's entries and what a start is sent) and
[app_data.odin](../src/bridge/app_data.odin) (the bridge). Routes and `ham-ctl`: [apps-api.md](apps-api.md). Wire and documents: [app_wire.odin](../src/contracts/app_wire.odin).

## Secrets

- **Where:** the Hub, per environment and name (`app_secrets`), as a vault token it cannot open. Every change or removal is the
  next version. Only the current ciphertext is kept, so a replaced value is gone from the Hub's tables.
- **Sealing:** the owner's device seals an `App_Secret_Document` with the vault, like other content. It names the app,
  the environment and the secret, so a mix-up at the Hub is refused. A hostile Hub
  could have another document sealed: [the Hub is trusted](app-grants.md#the-hub-is-trusted).
- **Reuse:** another environment or app of the owner may use a secret by reference. The device seals an
  `App_Secret_Reference_Document` that names both ends; a reference points at a value, never at another reference, and
  follows its changes.
- **Write-only:** no entry returns a value or ciphertext, only name, version, who changed it, when, and a reference's source.
- **At a start** the Hub sends the declared secrets of that process with `app_start`. The bridge opens them and
  puts them into the process environment, nowhere else: not the command, the session spec, a log or a reply. A bridge
  needs no secret of its own, so every bridge of the owner with an unlocked vault can start the app.
- **Versions:** each start, a restart too, uses the current version. A running process keeps what it has. `app_run_secrets`
  records the version before it is sent; for a reference, the source's.

| Reason | Meaning |
|---|---|
| `secret_missing` | no value; before a first start the run is refused with every missing name, a restart waits |
| `vault_locked` | the bridge's vault is locked; the run waits |
| `secret_locked` | sealed with a vault key this bridge does not hold; waits, and names the secret |
| `secret_unreadable` | damaged, from another vault, or meant for something else; waits, and names the secret |
| `secrets_too_large` | a process's secrets are over 512 KiB sealed; the run fails |

## Volumes

- **Where:** `<data_dir>/apps/<app>/<env>/volumes/<name>` on one bridge, owner-only, outside every checkout. The process gets the
  path in the variable its manifest names. Nothing but a deletion touches it: not a stop, a restart, another version, a
  rollback, pruned code, a removed grant or an archived app. `prod` and `dev` have their own.
- **Pinned:** the first run that uses a volume pins it to the bridge of the process (or script) that uses it (`app_volumes`). A
  run in which that process is bound to another bridge is refused (`volume_on_other_machine`), and so is a run in which
  processes on two machines use one volume. A volume never moves.
- **Never replaced by an empty one:** the bridge may make the directory only until a process had it. After that a missing
  directory blocks the start (`app_volume_missing`): restore it, or delete the volume to begin again.
- **One writer:** an unshared volume has one user at a time, process or script; a shared one may be used by a process and
  its scripts together, and never by two processes (`app_volume_in_use`). Starts of one environment exclude each other on
  the bridge, so two cannot find a volume free at once.
- **Deletion** needs the volume's name repeated, no open run in the environment, and an `App_Volume_Delete_Document` sealed
  by the owner's device, with the checks of a grant (bridge, environment, boot, 60 s, once). The Hub sends
  none of its own, but nothing stops a hostile one from having an order forged: [the Hub is trusted](app-grants.md#the-hub-is-trusted).
  The directory is moved aside first, so an interrupted deletion never leaves half a volume to start on. A
  volume of a removed bridge is only forgotten; its files stay on that machine.

## Limits

- A hostile Hub can hold a secret back or send an older version it kept. It cannot read, change or redirect one. It can
  have an empty directory made where a volume is missing, but not remove or replace one.
- Text that the owner's devices seal could be a secret document if someone else chose all of it. As with grants, a
  hostile Hub would have to place it.
- A secret is as safe as the process: its output, its children and the bridge's OS user can see it.
- A bridge that is removed and added again is another bridge to a volume.
- Rotating the vault does not seal stored secrets again. Set a secret again to do so.
- Volumes are not copied anywhere: losing the machine loses the data.
